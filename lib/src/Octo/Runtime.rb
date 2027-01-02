# frozen_string_literal: true

require "fileutils"
require "io/wait"
require "securerandom"
require "socket"

# Standalone zero-leak Ruby 3.3+/4.x runtime for the octopurs v1 binary wire protocol.
#
# Implements:
# - Handshake ("OCTO" + v1 + u16 LE hashLen + OCTO_SCHEMA_HASH -> 0x00 / 0x01 + u16 LE msgLen + msg)
# - 12-byte little-endian multiplexed framing (u32 payload_len, u32 req_id, u16 op_id, u8 flags, u8 status)
# - Unix Domain Sockets (UNIXServer / UNIXSocket) and TCP (TCPServer / TCPSocket)
# - Warm demand-grown thread pool for concurrent request dispatch, cancellation (0x04),
#   credited streaming (0x01/0x02/0x03/0x05), fire-and-forget (0x06), W3C traceparent (0x40),
#   transparent auto-SHM bytes (0x80000000), OCTO_TRACE=1 logging, OCTO_METRICS_UDP telemetry,
#   worker recycling (OCTO_MAX_REQUESTS / OCTO_MAX_MEMORY_MB), and Thread.main[:rb_event_loop]
#   interop for Octo.Aff.fromAff.
module OctoRt
  extend self

  FRAME_HDR_FMT = "VVvCC"
  I32_LE_FMT = "l<"
  U32_LE_FMT = "V"
  U16_LE_FMT = "v"
  F64_LE_FMT = "E"
  EMPTY_BYTES = (+"").b.freeze
  MAGIC_V1 = "OCTO\x01".b.freeze
  UDS_ONLY_BYTES = "uds-only".b.freeze
  INVALID_PROTO_MSG = "invalid protocol magic or version".b.freeze

  FLAG_UNARY = 0x00
  FLAG_STREAM_CHUNK = 0x01
  FLAG_STREAM_END = 0x02
  FLAG_STREAM_ERR = 0x03
  FLAG_CANCEL = 0x04
  FLAG_STREAM_CREDIT = 0x05
  FLAG_FORGET = 0x06
  FLAG_SHM_NEGOTIATE = 0x07
  FLAG_TRACE_CTX = 0x40

  AUTO_SHM_FLAG_BIT = 0x80000000
  MAX_WIRE_DEPTH = 64
  MAX_POOL_PER_TARGET = 16
  MAX_DISPATCH_WORKERS = 128

  TLS_HTTP_CTX = :_octo_http_ctx
  TLS_CANCEL_EV = :_octo_cancel_ev
  TLS_TIMEOUT_MS = :_octo_timeout_ms
  TLS_AUTO_SHM = :_octo_auto_shm
  TLS_LAST_AUTO_SHM_BYTES = :_octo_last_auto_shm_bytes

  class RpcTimeoutError < ::StandardError; end

  class CancelFlag
    def initialize
      @set = false
    end

    def set!
      @set = true
    end

    def set?
      @set
    end
  end

  class OctoWriter
    attr_reader :buf

    def initialize
      @buf = ::String.new(capacity: 256, encoding: ::Encoding::ASCII_8BIT)
    end
  end

  class OctoReader
    attr_reader :buf
    attr_accessor :pos, :depth

    def initialize(data)
      @buf = data
      @pos = 0
      @depth = 0
    end

    def take_byte
      if @pos >= @buf.bytesize
        raise ::RuntimeError, "octopurs wire EOF: need 1 bytes at #{@pos}/#{@buf.bytesize}"
      end
      b = @buf.getbyte(@pos)
      @pos += 1
      b
    end

    def take(n)
      if n < 0 || @pos + n > @buf.bytesize
        raise ::RuntimeError, "octopurs wire EOF: need #{n} bytes at #{@pos}/#{@buf.bytesize}"
      end
      return EMPTY_BYTES if n == 0

      slice = @buf.byteslice(@pos, n)
      @pos += n
      slice
    end
  end

  class ParLatch
    def initialize(n)
      @mu = ::Mutex.new
      @rem = n.to_i
    end

    def count_down
      @mu.synchronize do
        @rem -= 1
        @rem == 0
      end
    end
  end

  class WorkerPool
    def initialize(max_workers = MAX_DISPATCH_WORKERS)
      @max_workers = max_workers
      @mu = ::Mutex.new
      @queue = ::Thread::Queue.new
      @total = 0
      @idle = 0
      @closed = false
    end

    def post(&task)
      spawn_new = false
      @mu.synchronize do
        return if @closed

        if @idle == 0 && @total < @max_workers
          @total += 1
          spawn_new = true
        end
      end
      spawn_worker if spawn_new
      @queue.push(task)
      nil
    end

    def shutdown
      workers = 0
      @mu.synchronize do
        return if @closed

        @closed = true
        workers = @total
      end
      workers.times { @queue.push(nil) }
      nil
    end

    private

    def spawn_worker
      ::Thread.new do
        loop do
          @mu.synchronize { @idle += 1 }
          task = @queue.pop
          @mu.synchronize { @idle -= 1 }
          break if task.nil?

          begin
            task.call
          rescue ::StandardError
            nil
          end
        end
      ensure
        @mu.synchronize { @total -= 1 if @total > 0 }
      end
    end
  end

  # Thread-safe EventLoop bridge installed on Thread.main[:rb_event_loop] while
  # serve_uds_impl is active so Octo.Aff.fromAff timers and async FFI work seamlessly
  # from concurrent request worker threads.
  class OctoEventLoop
    def initialize
      @mu = ::Mutex.new
      @microtasks = []
      @timers = []
      @next_timer_id = 0
      @readers = {}
      @writers = {}
      @bg_queue = ::Thread::Queue.new
      @bg_count = 0
      @wake_r, @wake_w = ::IO.pipe
      @stopped = false
      @thread = nil
    end

    def now_ms
      ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) * 1000.0
    end

    def next_tick(fn = nil, &blk)
      cb = fn || blk
      return nil unless cb

      wrapped = wrap_with_tls(cb)
      @mu.synchronize { @microtasks << wrapped }
      wake!
      nil
    end

    def set_timeout(ms, fn = nil, &blk)
      cb = fn || blk
      wrapped = wrap_with_tls(cb)
      delay = ms.to_f
      delay = 0.0 if delay.nan? || delay < 0.0
      due = now_ms + delay
      id = nil
      @mu.synchronize do
        id = (@next_timer_id += 1)
        @timers << [due, id, wrapped, false]
      end
      wake!
      id
    end

    def clear_timeout(id)
      @mu.synchronize do
        @timers.each { |t| t[3] = true if t[1] == id }
      end
      nil
    end

    def add_reader(io, cb)
      @mu.synchronize { @readers[io] = cb }
      wake!
      nil
    end

    def remove_reader(io)
      @mu.synchronize { @readers.delete(io) }
      wake!
      nil
    end

    def add_writer(io, cb)
      @mu.synchronize { @writers[io] = cb }
      wake!
      nil
    end

    def remove_writer(io)
      @mu.synchronize { @writers.delete(io) }
      wake!
      nil
    end

    def ensure_wakeup_pipe
      nil
    end

    def wake!
      w = @wake_w
      return nil if w.nil? || w.closed?

      begin
        w.write_nonblock(".")
      rescue ::IO::WaitWritable, ::IOError, ::Errno::EPIPE
        nil
      end
      nil
    end

    def spawn_thread(&work)
      @mu.synchronize { @bg_count += 1 }
      ::Thread.new do
        begin
          cb = work.call
          @bg_queue.push(cb) if cb
        ensure
          @mu.synchronize { @bg_count -= 1 }
          wake!
        end
      end
    end

    def post_from_thread(cb)
      @bg_queue.push(cb)
      wake!
      nil
    end

    def stop!
      @mu.synchronize { @stopped = true }
      wake!
      nil
    end

    def has_work?
      return true unless @bg_queue.empty?

      @mu.synchronize do
        return true unless @microtasks.empty?
        return true if @bg_count > 0
        return true unless @readers.empty?
        return true unless @writers.empty?

        @timers.any? { |t| !t[3] }
      end
    end

    def start_background
      @thread = ::Thread.new { pump_loop }
      self
    end

    def stop_and_join
      stop!
      thr = @thread
      thr.join(1.0) if thr && thr.alive?
      begin
        @wake_r.close unless @wake_r.closed?
      rescue ::IOError
        nil
      end
      begin
        @wake_w.close unless @wake_w.closed?
      rescue ::IOError
        nil
      end
      nil
    end

    def run
      nil
    end

    private

    def wrap_with_tls(cb)
      return cb unless cb

      snap = OctoRt.snapshot_tls
      -> {
        prev = OctoRt.snapshot_tls
        OctoRt.restore_tls(snap)
        begin
          cb.call
        ensure
          OctoRt.restore_tls(prev)
        end
      }
    end

    def drain_microtasks
      loop do
        while !@bg_queue.empty?
          cb = begin
            @bg_queue.pop(true)
          rescue ::ThreadError
            nil
          end
          begin
            cb.call if cb
          rescue ::StandardError
            nil
          end
        end

        batch = nil
        @mu.synchronize do
          unless @microtasks.empty?
            batch = @microtasks
            @microtasks = []
          end
        end
        break if batch.nil?

        batch.each do |fn|
          begin
            fn.call
          rescue ::StandardError
            nil
          end
        end
      end
    end

    def pump_loop
      loop do
        drain_microtasks
        stopped = false
        ready_timers = []
        next_due = nil
        r_ios = nil
        w_ios = nil
        now = now_ms

        @mu.synchronize do
          stopped = @stopped
          unless stopped
            @timers.reject! { |t| t[3] }
            @timers.reject! do |t|
              if t[0] <= now
                ready_timers << t
                true
              else
                next_due = t[0] if next_due.nil? || t[0] < next_due
                false
              end
            end
            if ready_timers.empty? && @microtasks.empty? && @bg_queue.empty?
              r_ios = @readers.keys
              r_ios << @wake_r unless @wake_r.closed?
              w_ios = @writers.keys
            end
          end
        end

        break if stopped

        unless ready_timers.empty?
          ready_timers.sort_by! { |t| [t[0], t[1]] }
          ready_timers.each do |t|
            next if t[3]

            begin
              t[2].call
            rescue ::StandardError
              nil
            end
          end
          next
        end

        next if r_ios.nil?

        timeout = next_due ? [(next_due - now_ms) / 1000.0, 0.0].max : nil
        begin
          rr, ww = ::IO.select(r_ios, w_ios, nil, timeout)
        rescue ::IOError
          @mu.synchronize do
            @readers.delete_if { |io, _| io.closed? }
            @writers.delete_if { |io, _| io.closed? }
          end
          next
        rescue ::Errno::EINTR
          next
        end

        if rr
          rr.each do |io|
            if io.equal?(@wake_r)
              begin
                loop { io.read_nonblock(1024) }
              rescue ::IO::WaitReadable, ::IOError, ::EOFError
                nil
              end
            else
              cb = @mu.synchronize { @readers[io] }
              begin
                cb.call(io) if cb
              rescue ::StandardError
                nil
              end
            end
          end
        end

        if ww
          ww.each do |io|
            cb = @mu.synchronize { @writers[io] }
            begin
              cb.call(io) if cb
            rescue ::StandardError
              nil
            end
          end
        end
      end
    end
  end

  class Responder
    def initialize(req_id, op_id, sock, write_lock, cancel_ev, noop: false, on_done: nil)
      @req_id = req_id
      @op_id = op_id
      @sock = sock
      @write_lock = write_lock
      @cancel_ev = cancel_ev
      @noop = noop
      @on_done = on_done
      @lock = ::Mutex.new
      @cv = ::ConditionVariable.new
      @replied = false
      @completed = false
      @credits = OctoRt.stream_window_size
    end

    def cancel!
      @cancel_ev.set!
      @lock.synchronize { @cv.broadcast }
      finish_once!
    end

    def add_credits(n)
      return if n <= 0

      @lock.synchronize do
        @credits += n
        @cv.broadcast
      end
    end

    def send_terminal(flags, status, payload)
      if @noop || @cancel_ev.set?
        finish_once!
        return
      end
      should_send = false
      @lock.synchronize do
        unless @replied
          @replied = true
          should_send = true
        end
      end
      return unless should_send

      @write_lock.synchronize do
        begin
          OctoRt.write_frame(@sock, @req_id, @op_id, flags, status, payload)
        rescue ::StandardError
          nil
        end
      end
      finish_once!
    end

    def send_chunk(payload)
      return if @noop

      @lock.synchronize do
        while @credits <= 0 && !@replied && !@cancel_ev.set?
          @cv.wait(@lock, 0.1)
        end
        return if @replied || @cancel_ev.set?

        @credits -= 1
      end
      @write_lock.synchronize do
        begin
          OctoRt.write_frame(@sock, @req_id, @op_id, FLAG_STREAM_CHUNK, 0, payload)
        rescue ::StandardError
          nil
        end
      end
    end

    def finish_once!
      cb = nil
      @lock.synchronize do
        return if @completed

        @completed = true
        cb = @on_done
        @on_done = nil
      end
      cb.call if cb
    end
  end

  class RecycleController
    def initialize(max_requests, max_mem_mb, stop_flag, wake_stop)
      @max_requests = max_requests
      @max_mem_bytes = max_mem_mb > 0 ? max_mem_mb * 1024 * 1024 : 0
      @stop_flag = stop_flag
      @wake_stop = wake_stop
      @lock = ::Mutex.new
      @cv = ::ConditionVariable.new
      @handled = 0
      @in_flight = 0
    end

    def begin_req
      @lock.synchronize { @in_flight += 1 }
    end

    def end_req(op_id)
      trigger = false
      @lock.synchronize do
        @in_flight -= 1 if @in_flight > 0
        if op_id != 0
          @handled += 1
          if @max_requests > 0 && @handled >= @max_requests
            trigger = true
          elsif @max_mem_bytes > 0 && OctoRt.current_rss_bytes >= @max_mem_bytes
            trigger = true
          end
        end
        @cv.broadcast if @in_flight == 0
      end
      if trigger && !@stop_flag[0]
        @stop_flag[0] = true
        @wake_stop.call
      end
    end

    def wait_drain(timeout_s = 2.0)
      deadline = OctoRt.mono_s + timeout_s
      @lock.synchronize do
        while @in_flight > 0
          rem = deadline - OctoRt.mono_s
          break if rem <= 0.0

          @cv.wait(@lock, rem)
        end
      end
    end
  end

  @seq_lock = ::Mutex.new
  @seq = 0
  @hooks_lock = ::Mutex.new
  @shutdown_hooks = []
  @pool_lock = ::Mutex.new
  @peer_pool = {}
  @metrics_lock = ::Mutex.new
  @metrics_init = false
  @metrics_sock = nil
  @metrics_host = nil
  @metrics_port = nil
  @auto_shm_lock = ::Mutex.new
  @auto_shm_init = false
  @auto_shm_threshold = 65536
  @auto_shm_run_dir_set = false
  @default_auto_shm = false
  @target_unix_cache = {}
  @dispatch_pool = WorkerPool.new(MAX_DISPATCH_WORKERS)

  def mono_s
    ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
  end

  def mono_ns
    ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :nanosecond)
  end

  def next_seq
    @seq_lock.synchronize { @seq += 1 }
  end

  def i32(v)
    ((v.to_i + 0x80000000) & 0xFFFFFFFF) - 0x80000000
  end

  def to_bytes(val)
    return val if val.is_a?(::String) && val.encoding == ::Encoding::ASCII_8BIT
    return val.raw_bytes if val.respond_to?(:raw_bytes)
    return val.b if val.is_a?(::String)

    val.to_s.b
  end

  def invoke_effect(fn)
    fn.call if fn.respond_to?(:call)
  end

  def invoke_cb1(fn, arg)
    res = fn.call(arg)
    res.call if res.respond_to?(:call)
  end

  def snapshot_tls
    t = ::Thread.current
    [
      t[TLS_HTTP_CTX],
      t[TLS_CANCEL_EV],
      t[TLS_TIMEOUT_MS] || 0,
      t[TLS_AUTO_SHM]
    ]
  end

  def restore_tls(snap)
    t = ::Thread.current
    t[TLS_HTTP_CTX] = snap[0]
    t[TLS_CANCEL_EV] = snap[1]
    t[TLS_TIMEOUT_MS] = snap[2]
    t[TLS_AUTO_SHM] = snap[3]
  end

  def clear_tls
    t = ::Thread.current
    t[TLS_HTTP_CTX] = nil
    t[TLS_CANCEL_EV] = nil
    t[TLS_TIMEOUT_MS] = 0
    t[TLS_AUTO_SHM] = nil
  end

  def init_auto_shm_cfg
    return if @auto_shm_init

    @auto_shm_lock.synchronize do
      return if @auto_shm_init

      raw = (::ENV["OCTO_SHM_AUTO_BYTES"] || "").strip
      if !raw.empty?
        begin
          v = ::Kernel.Integer(raw, 10)
          @auto_shm_threshold = v > 0 ? v : 0
        rescue ::ArgumentError
          @auto_shm_threshold = 65536
        end
      else
        @auto_shm_threshold = 65536
      end
      @auto_shm_run_dir_set = !(::ENV["OCTO_RUN_DIR"] || "").empty?
      @default_auto_shm = @auto_shm_threshold > 0 && @auto_shm_run_dir_set
      @auto_shm_init = true
    end
  end

  def set_default_auto_shm(val)
    @default_auto_shm = val
  end

  def auto_shm_threshold
    init_auto_shm_cfg
    @auto_shm_threshold
  end

  def auto_shm_enabled_env?
    init_auto_shm_cfg
    @auto_shm_threshold > 0 && @auto_shm_run_dir_set
  end

  def target_is_local_unix?(target)
    return false if target.nil? || target.empty?

    cached = @auto_shm_lock.synchronize { @target_unix_cache[target] }
    return cached unless cached.nil?

    upper = target.upcase
    ep = parse_octo_addr("OCTO_ADDR_#{upper}", "OCTO_SOCK_#{upper}")
    ok = !ep.nil? && ep[0] == :unix
    @auto_shm_lock.synchronize { @target_unix_cache[target] = ok }
    ok
  end

  def auto_shm_allowed?
    init_auto_shm_cfg
    return false if @auto_shm_threshold <= 0 || !@auto_shm_run_dir_set

    ov = ::Thread.current[TLS_AUTO_SHM]
    ov.nil? ? @default_auto_shm : !!ov
  end

  def push_auto_shm_for_target(target)
    init_auto_shm_cfg
    return false if @auto_shm_threshold <= 0 || !@auto_shm_run_dir_set

    t = ::Thread.current
    prev_ov = t[TLS_AUTO_SHM]
    prev = prev_ov.nil? ? @default_auto_shm : !!prev_ov
    want = target_is_local_unix?(target)
    t[TLS_AUTO_SHM] = (want == @default_auto_shm) ? nil : want
    prev
  end

  def pop_auto_shm(prev)
    init_auto_shm_cfg
    return nil if @auto_shm_threshold <= 0 || !@auto_shm_run_dir_set

    b = !!prev
    ::Thread.current[TLS_AUTO_SHM] = (b == @default_auto_shm) ? nil : b
    nil
  end

  def octo_shm_dir
    d = ::ENV["OCTO_RUN_DIR"]
    d = "/tmp/octopurs" if d.nil? || d.empty?
    ::FileUtils.mkdir_p(d)
    d
  end

  def valid_auto_shm_path?(path)
    return false if path.nil? || path.empty? || path.include?("..")

    clean_p = ::File.expand_path(path)
    clean_dir = ::File.expand_path(octo_shm_dir)
    return false unless ::File.dirname(clean_p) == clean_dir

    base = ::File.basename(clean_p)
    base.start_with?("octo-abuf-") && base.end_with?(".shm")
  end

  def write_auto_shm_file(raw)
    seq = next_seq
    path = ::File.join(octo_shm_dir, "octo-abuf-rb-#{::Process.pid}-#{seq}.shm")
    begin
      ::File.open(path, ::File::CREAT | ::File::WRONLY | ::File::TRUNC | ::File::BINARY, 0o600) do |f|
        f.write(raw) if raw.bytesize > 0
      end
      path
    rescue ::SystemCallError, ::IOError
      begin
        ::File.unlink(path)
      rescue ::SystemCallError
        nil
      end
      nil
    end
  end

  def read_and_unlink_auto_shm_file(path, byte_len)
    unless valid_auto_shm_path?(path)
      raise ::RuntimeError, "octopurs wire invalid auto-SHM path: #{path.inspect}"
    end

    begin
      return EMPTY_BYTES if byte_len == 0

      data = ::File.binread(path, byte_len)
      if data.nil? || data.bytesize != byte_len
        got = data ? data.bytesize : 0
        raise ::RuntimeError, "octopurs auto-SHM size mismatch #{path}: got #{got} want #{byte_len}"
      end
      data
    ensure
      begin
        ::File.unlink(path)
      rescue ::SystemCallError
        nil
      end
    end
  end

  def parse_w3c_traceparent(raw)
    return nil if raw.nil? || raw.empty?

    parts = raw.strip.downcase.split("-")
    return nil unless parts.length == 4

    ver, tid, pid, fl = parts
    return nil unless ver.bytesize == 2 && ver != "ff" && ver.match?(/\A[0-9a-f]{2}\z/)
    return nil unless tid.bytesize == 32 && tid != ("0" * 32) && tid.match?(/\A[0-9a-f]{32}\z/)
    return nil unless pid.bytesize == 16 && pid != ("0" * 16) && pid.match?(/\A[0-9a-f]{16}\z/)
    return nil unless fl.bytesize == 2 && fl.match?(/\A[0-9a-f]{2}\z/)

    [ver, tid, pid, fl]
  end

  def random_hex_bytes(n)
    raw = ::SecureRandom.random_bytes(n)
    if n > 0 && raw.bytes.all?(&:zero?)
      raw = raw.dup
      raw.setbyte(n - 1, 1)
    end
    raw.unpack1("H*")
  end

  def make_outgoing_trace_payload(base_flags, pl)
    ctx = ::Thread.current[TLS_HTTP_CTX]
    tp = (ctx && ctx["traceparent"] && !ctx["traceparent"].empty?) ? ctx["traceparent"] : (::ENV["OCTO_TRACEPARENT"] || "").strip
    ts = if ctx && ctx["tracestate"] && !ctx["tracestate"].empty?
           ctx["tracestate"]
         elsif !tp.empty?
           (::ENV["OCTO_TRACESTATE"] || "").strip
         else
           ""
         end
    parsed = parse_w3c_traceparent(tp)
    return [base_flags, pl, ""] if parsed.nil?

    _ver, tid, _old_pid, fl = parsed
    child_span = random_hex_bytes(8)
    child_tp = "00-#{tid}-#{child_span}-#{fl}".b
    ts_b = ts.encode(::Encoding::UTF_8).b
    ts_b = ts_b.byteslice(0, 4096) if ts_b.bytesize > 4096
    wrapped = [child_tp.bytesize].pack(U16_LE_FMT) + child_tp + [ts_b.bytesize].pack(U16_LE_FMT) + ts_b + pl
    [base_flags | FLAG_TRACE_CTX, wrapped, child_span]
  end

  def unpack_incoming_trace_payload(flags, payload)
    return [flags, payload, nil] if (flags & FLAG_TRACE_CTX) == 0

    base_flags = flags & (~FLAG_TRACE_CTX)
    return [base_flags, payload, nil] if payload.bytesize < 4

    tp_len = payload.byteslice(0, 2).unpack1(U16_LE_FMT)
    return [base_flags, payload, nil] if 2 + tp_len + 2 > payload.bytesize

    tp = payload.byteslice(2, tp_len).force_encoding(::Encoding::UTF_8).scrub("\uFFFD")
    off = 2 + tp_len
    ts_len = payload.byteslice(off, 2).unpack1(U16_LE_FMT)
    return [base_flags, payload, nil] if off + 2 + ts_len > payload.bytesize

    ts = payload.byteslice(off + 2, ts_len).force_encoding(::Encoding::UTF_8).scrub("\uFFFD")
    body = payload.byteslice(off + 2 + ts_len, payload.bytesize - (off + 2 + ts_len)) || EMPTY_BYTES
    parsed = parse_w3c_traceparent(tp)
    tid = parsed ? parsed[1] : ""
    ctx = {
      "method" => "",
      "path" => "",
      "authBearer" => "",
      "sessionCookie" => "",
      "userAgent" => "",
      "remoteAddr" => "",
      "traceId" => tid,
      "traceparent" => tp,
      "tracestate" => ts,
      "clientId" => ""
    }
    [base_flags, body, ctx]
  end

  def empty_http_context
    {
      "method" => "",
      "path" => "",
      "authBearer" => "",
      "sessionCookie" => "",
      "userAgent" => "",
      "remoteAddr" => "",
      "traceId" => "",
      "traceparent" => "",
      "tracestate" => "",
      "clientId" => ""
    }
  end

  def register_shutdown_hook(hook)
    @hooks_lock.synchronize { @shutdown_hooks << hook }
    nil
  end

  def run_shutdown_hooks
    hooks = @hooks_lock.synchronize do
      list = @shutdown_hooks.dup
      @shutdown_hooks.clear
      list
    end
    hooks.reverse_each do |h|
      begin
        invoke_effect(h)
      rescue ::StandardError
        nil
      end
    end
  end

  def parse_octo_addr(primary_env, legacy_env)
    raw = ::ENV[primary_env]
    if (raw.nil? || raw.empty?) && legacy_env && !legacy_env.empty?
      raw = ::ENV[legacy_env]
    end
    return nil if raw.nil? || raw.empty?

    if raw.start_with?("tcp://")
      rest = raw.byteslice(6, raw.bytesize - 6)
      idx = rest.rindex(":")
      return nil if idx.nil?

      host = rest.byteslice(0, idx)
      port_s = rest.byteslice(idx + 1, rest.bytesize - idx - 1)
      return nil if port_s.nil? || port_s.empty?

      [:tcp, host.empty? ? "127.0.0.1" : host, port_s.to_i]
    elsif raw.start_with?("unix://")
      [:unix, raw.byteslice(7, raw.bytesize - 7)]
    else
      [:unix, raw]
    end
  end

  def connect_addr(ep, timeout_s)
    if ep[0] == :unix
      sock = ::UNIXSocket.new(ep[1])
      sock.sync = true
      sock
    else
      sock = ::Socket.tcp(ep[1], ep[2], connect_timeout: timeout_s)
      sock.setsockopt(::Socket::IPPROTO_TCP, ::Socket::TCP_NODELAY, 1)
      sock.sync = true
      sock
    end
  end

  def write_all(sock, data)
    total = data.bytesize
    return if total == 0

    written = 0
    while written < total
      chunk = written == 0 ? data : data.byteslice(written, total - written)
      n = sock.write(chunk)
      raise ::IOError, "short socket write" if n.nil? || n <= 0

      written += n
    end
  end

  def read_exact(sock, n, deadline = nil)
    return EMPTY_BYTES if n == 0

    if deadline.nil?
      data = sock.read(n)
      raise ::EOFError, "octopurs socket closed" if data.nil? || data.bytesize < n

      return data
    end

    # Fast path: try one non-blocking read first (zero exception allocation).
    first = sock.read_nonblock(n, exception: false)
    if first.is_a?(::String)
      return first if first.bytesize == n

      buf = ::String.new(first, capacity: n, encoding: ::Encoding::ASCII_8BIT)
      rem = n - first.bytesize
    elsif first.nil?
      raise ::EOFError, "octopurs socket closed"
    else
      buf = ::String.new(capacity: n, encoding: ::Encoding::ASCII_8BIT)
      rem = n
    end

    while rem > 0
      rem_s = deadline - mono_s
      raise RpcTimeoutError, "octopurs socket read timeout" if rem_s <= 0.0

      ready = sock.wait_readable(rem_s)
      raise RpcTimeoutError, "octopurs socket read timeout" if ready.nil?

      part = sock.read_nonblock(rem, exception: false)
      next if part == :wait_readable
      raise ::EOFError, "octopurs socket closed" if part.nil?

      buf << part
      rem -= part.bytesize
    end
    buf
  end

  def write_frame(sock, req_id, op_id, flags, status, payload)
    hdr = [payload.bytesize, req_id & 0xFFFFFFFF, op_id & 0xFFFF, flags & 0xFF, status & 0xFF].pack(FRAME_HDR_FMT)
    if payload.empty?
      write_all(sock, hdr)
    elsif payload.bytesize <= 65536
      write_all(sock, hdr + payload)
    else
      write_all(sock, hdr)
      write_all(sock, payload)
    end
  end

  def read_frame(sock, deadline = nil)
    hdr = read_exact(sock, 12, deadline)
    plen, req_id, op_id, flags, status = hdr.unpack(FRAME_HDR_FMT)
    body = plen > 0 ? read_exact(sock, plen, deadline) : EMPTY_BYTES
    [req_id, op_id, flags, status, body]
  end

  def client_handshake(sock, deadline)
    h = (::ENV["OCTO_SCHEMA_HASH"] || "").encode(::Encoding::UTF_8).b
    write_all(sock, MAGIC_V1 + [h.bytesize].pack(U16_LE_FMT) + h)
    st = read_exact(sock, 1, deadline).getbyte(0)
    if st != 0
      mlen = read_exact(sock, 2, deadline).unpack1(U16_LE_FMT)
      msg = mlen > 0 ? read_exact(sock, mlen, deadline).force_encoding(::Encoding::UTF_8).scrub("\uFFFD") : ""
      raise ::RuntimeError, "octopurs handshake rejected: #{msg}"
    end
  end

  def server_handshake(sock)
    deadline = mono_s + 10.0
    begin
      hdr = read_exact(sock, 7, deadline)
    rescue ::StandardError
      return false
    end
    hlen = hdr.byteslice(5, 2).unpack1(U16_LE_FMT)
    begin
      hbytes = hlen > 0 ? read_exact(sock, hlen, deadline) : EMPTY_BYTES
    rescue ::StandardError
      return false
    end
    if hdr.byteslice(0, 4) != "OCTO".b || hdr.getbyte(4) != 1
      begin
        write_all(sock, "\x01".b + [INVALID_PROTO_MSG.bytesize].pack(U16_LE_FMT) + INVALID_PROTO_MSG)
      rescue ::StandardError
        nil
      end
      return false
    end
    expected = ::ENV["OCTO_SCHEMA_HASH"] || ""
    got = hbytes.force_encoding(::Encoding::UTF_8).scrub("\uFFFD")
    if !expected.empty? && got != expected
      msg = "schema hash mismatch: got #{got} expected #{expected}".b
      begin
        write_all(sock, "\x01".b + [msg.bytesize].pack(U16_LE_FMT) + msg)
      rescue ::StandardError
        nil
      end
      return false
    end
    begin
      write_all(sock, "\x00".b)
    rescue ::StandardError
      return false
    end
    true
  end

  def call_timeout_s
    base_ms = 30000
    env_ms = ::ENV["OCTO_CALL_TIMEOUT_MS"]
    if env_ms && !env_ms.empty?
      v = env_ms.to_i
      base_ms = v if v > 0
    end
    scoped = ::Thread.current[TLS_TIMEOUT_MS] || 0
    if scoped > 0 && scoped < base_ms
      scoped / 1000.0
    else
      base_ms / 1000.0
    end
  end

  def stream_window_size
    env_w = ::ENV["OCTO_STREAM_WINDOW"]
    if env_w && !env_w.empty?
      v = env_w.to_i
      return v if v > 0
    end
    64
  end

  def emit_rpc_metric(self_name, target, op_id, status, ms)
    unless @metrics_init
      @metrics_lock.synchronize do
        unless @metrics_init
          raw = (::ENV["OCTO_METRICS_UDP"] || "").strip
          idx = raw.rindex(":")
          if idx
            host = raw.byteslice(0, idx)
            port = raw.byteslice(idx + 1, raw.bytesize - idx - 1).to_i
            if port > 0
              begin
                @metrics_host = host.empty? ? "127.0.0.1" : host
                @metrics_port = port
                @metrics_sock = ::UDPSocket.new
              rescue ::StandardError
                @metrics_sock = nil
                @metrics_host = nil
                @metrics_port = nil
              end
            end
          end
          @metrics_init = true
        end
      end
    end
    sock = @metrics_sock
    return if sock.nil?

    begin
      line = ::Kernel.format("%s %s %d %s %.4f\n", self_name, target, op_id, status, ms)
      sock.send(line, 0, @metrics_host, @metrics_port)
    rescue ::StandardError
      nil
    end
  end

  def invalidate_peer_pool(target)
    old = @pool_lock.synchronize { @peer_pool.delete(target) || [] }
    old.each do |s|
      begin
        s.close unless s.closed?
      rescue ::StandardError
        nil
      end
    end
  end

  def dial_peer(target, timeout_s)
    upper = target.upcase
    ep = parse_octo_addr("OCTO_ADDR_#{upper}", "OCTO_SOCK_#{upper}")
    raise ::RuntimeError, "missing OCTO_ADDR_#{upper}" if ep.nil?

    last_err = "unknown error"
    100.times do
      sock = nil
      begin
        c_timeout = timeout_s < 5.0 ? timeout_s : 5.0
        sock = connect_addr(ep, c_timeout)
        client_handshake(sock, mono_s + c_timeout)
        return sock
      rescue ::RuntimeError => re
        begin
          sock.close if sock && !sock.closed?
        rescue ::StandardError
          nil
        end
        raise re if re.message.include?("handshake rejected:")

        last_err = re.message
        ::Kernel.sleep(0.025)
      rescue ::StandardError => exc
        begin
          sock.close if sock && !sock.closed?
        rescue ::StandardError
          nil
        end
        last_err = exc.message
        ::Kernel.sleep(0.025)
      end
    end
    raise ::RuntimeError, "connect (#{target}): #{last_err}"
  end

  def borrow_peer(target, timeout_s)
    sock = @pool_lock.synchronize do
      lst = @peer_pool[target]
      lst && !lst.empty? ? lst.pop : nil
    end
    return sock if sock && !sock.closed?

    dial_peer(target, timeout_s)
  end

  def return_peer(target, sock)
    return if sock.nil? || sock.closed?

    stored = @pool_lock.synchronize do
      lst = (@peer_pool[target] ||= [])
      if lst.length < MAX_POOL_PER_TARGET
        lst.push(sock)
        true
      else
        false
      end
    end
    return if stored

    begin
      sock.close
    rescue ::StandardError
      nil
    end
  end

  def self_target_name
    s = ::ENV["OCTO_SELF"]
    (s.nil? || s.empty?) ? "ruby" : s
  end

  def trace_enabled?
    ::ENV["OCTO_TRACE"] == "1"
  end

  def format_trace_tags(child_span)
    ctx = ::Thread.current[TLS_HTTP_CTX]
    tid = ctx ? (ctx["traceId"] || "") : ""
    if !tid.empty? && !child_span.empty?
      " trace=#{tid} span=#{child_span}"
    elsif !tid.empty?
      " trace=#{tid}"
    elsif !child_span.empty?
      " span=#{child_span}"
    else
      ""
    end
  end

  def utf8_bytes(s)
    return to_bytes(s) unless s.is_a?(::String)

    s.encoding == ::Encoding::UTF_8 ? s.b : s.encode(::Encoding::UTF_8).b
  end

  def call_uds(target, op_id, site, payload, on_err, on_ok)
    t0 = mono_ns
    t = ::Thread.current
    ab = t[TLS_LAST_AUTO_SHM_BYTES] || 0
    t[TLS_LAST_AUTO_SHM_BYTES] = 0
    pl = to_bytes(payload)
    wire_flags, wire_pl, child_span = make_outgoing_trace_payload(FLAG_UNARY, pl)
    timeout_s = call_timeout_s
    self_name = self_target_name
    last_err = "unknown error"
    got_reply = false
    reply_status = 0
    reply_body = EMPTY_BYTES

    6.times do |attempt|
      if attempt > 0
        backoff = 0.05 * attempt
        ::Kernel.sleep(backoff < 0.25 ? backoff : 0.25)
      end
      sock = nil
      req_id = 0
      begin
        sock = borrow_peer(target, timeout_s)
        req_id = next_seq
        deadline = mono_s + timeout_s
        write_frame(sock, req_id, op_id, wire_flags, 0, wire_pl)
        _rid, _oid, _fl, status, body = read_frame(sock, deadline)
        return_peer(target, sock)
        got_reply = true
        reply_status = status
        reply_body = body
        break
      rescue RpcTimeoutError
        if sock && !sock.closed?
          if req_id != 0
            begin
              write_frame(sock, req_id, op_id, FLAG_CANCEL, 0, EMPTY_BYTES)
            rescue ::StandardError
              nil
            end
          end
          begin
            sock.close
          rescue ::StandardError
            nil
          end
        end
        ms = (mono_ns - t0) / 1_000_000.0
        emit_rpc_metric(self_name, target, op_id, "error", ms)
        invoke_cb1(on_err, "octopurs RPC timeout calling #{target}##{op_id}")
        return nil
      rescue ::StandardError => exc
        if sock && !sock.closed?
          begin
            sock.close
          rescue ::StandardError
            nil
          end
        end
        msg = exc.message
        if msg.include?("handshake rejected:")
          invoke_cb1(on_err, msg)
          return nil
        end
        invalidate_peer_pool(target)
        last_err = msg
      end
    end

    ms = (mono_ns - t0) / 1_000_000.0
    unless got_reply
      emit_rpc_metric(self_name, target, op_id, "error", ms)
      invoke_cb1(on_err, last_err)
      return nil
    end

    if reply_status != 0
      emit_rpc_metric(self_name, target, op_id, "error", ms)
      invoke_cb1(on_err, reply_body.force_encoding(::Encoding::UTF_8).scrub("\uFFFD"))
      return nil
    end

    emit_rpc_metric(self_name, target, op_id, "ok", ms)
    if trace_enabled?
      tp = format_trace_tags(child_span)
      ab_tag = ab > 0 ? " [auto-shm=#{ab}B]" : ""
      ms_s = ms < 0.1 ? ::Kernel.format("%.3f", ms) : ::Kernel.format("%.2f", ms)
      $stderr.puts("[ipc] #{self_name} -> #{target}##{op_id} (#{site})#{tp}#{ab_tag} in=#{pl.bytesize}B out=#{reply_body.bytesize}B #{ms_s}ms")
      $stderr.flush
    end
    invoke_cb1(on_ok, reply_body)
    nil
  end

  def call_forget_uds(target, op_id, site, payload, on_err, on_done)
    t0 = mono_ns
    ::Thread.current[TLS_LAST_AUTO_SHM_BYTES] = 0
    pl = to_bytes(payload)
    wire_flags, wire_pl, child_span = make_outgoing_trace_payload(FLAG_FORGET, pl)
    timeout_s = call_timeout_s
    self_name = self_target_name
    last_err = "unknown error"
    sent = false

    6.times do |attempt|
      if attempt > 0
        backoff = 0.05 * attempt
        ::Kernel.sleep(backoff < 0.25 ? backoff : 0.25)
      end
      sock = nil
      begin
        sock = borrow_peer(target, timeout_s)
        req_id = next_seq
        write_frame(sock, req_id, op_id, wire_flags, 0, wire_pl)
        return_peer(target, sock)
        sent = true
        break
      rescue ::StandardError => exc
        if sock && !sock.closed?
          begin
            sock.close
          rescue ::StandardError
            nil
          end
        end
        msg = exc.message
        if msg.include?("handshake rejected:")
          invoke_cb1(on_err, msg)
          return nil
        end
        invalidate_peer_pool(target)
        last_err = msg
      end
    end

    unless sent
      invoke_cb1(on_err, last_err)
      return nil
    end

    ms = (mono_ns - t0) / 1_000_000.0
    emit_rpc_metric(self_name, target, op_id, "ok", ms)
    if trace_enabled?
      tp = format_trace_tags(child_span)
      $stderr.puts("[ipc] #{self_name} -> #{target}##{op_id} (#{site})#{tp} forget in=#{pl.bytesize}B #{::Kernel.format('%.2f', ms)}ms")
      $stderr.flush
    end
    invoke_effect(on_done)
    nil
  end

  def call_stream_uds(target, op_id, site, payload, on_chunk, on_err, on_done)
    t0 = mono_ns
    ::Thread.current[TLS_LAST_AUTO_SHM_BYTES] = 0
    pl = to_bytes(payload)
    wire_flags, wire_pl, child_span = make_outgoing_trace_payload(FLAG_UNARY, pl)
    timeout_s = call_timeout_s
    self_name = self_target_name
    sock = nil
    req_id = next_seq
    err_msg = nil
    done_ok = false
    chunks = 0
    total_out = 0

    begin
      deadline = mono_s + timeout_s
      begin
        sock = dial_peer(target, timeout_s)
        write_frame(sock, req_id, op_id, wire_flags, 0, wire_pl)
      rescue RpcTimeoutError
        err_msg = "octopurs stream timeout calling #{target}##{op_id}"
      rescue ::StandardError => exc
        err_msg = exc.message
      end

      if err_msg.nil?
        half_win = stream_window_size / 2
        refill_at = half_win > 0 ? half_win : 1
        unacked = 0

        loop do
          frame = nil
          begin
            frame = read_frame(sock, deadline)
          rescue RpcTimeoutError
            if sock && !sock.closed?
              begin
                write_frame(sock, req_id, op_id, FLAG_CANCEL, 0, EMPTY_BYTES)
              rescue ::StandardError
                nil
              end
            end
            err_msg = "octopurs stream timeout calling #{target}##{op_id}"
            break
          rescue ::StandardError => exc
            err_msg = exc.message
            break
          end

          _rid, _oid, flags, status, body = frame
          if status != 0 || flags == FLAG_STREAM_ERR
            err_msg = body.force_encoding(::Encoding::UTF_8).scrub("\uFFFD")
            break
          end

          if flags == FLAG_STREAM_CHUNK
            chunks += 1
            total_out += body.bytesize
            invoke_cb1(on_chunk, body)
            unacked += 1
            if unacked >= refill_at
              begin
                write_frame(sock, req_id, op_id, FLAG_STREAM_CREDIT, 0, [unacked].pack(U32_LE_FMT))
                unacked = 0
              rescue ::StandardError => exc
                err_msg = exc.message
                break
              end
            end
          else
            done_ok = true
            break
          end
        end
      end
    ensure
      if sock && !sock.closed?
        begin
          sock.close
        rescue ::StandardError
          nil
        end
      end
    end

    ms = (mono_ns - t0) / 1_000_000.0
    if done_ok
      emit_rpc_metric(self_name, target, op_id, "ok", ms)
      if trace_enabled?
        tp = format_trace_tags(child_span)
        $stderr.puts("[ipc] #{self_name} -> #{target}##{op_id} (#{site})#{tp} stream chunks=#{chunks} in=#{pl.bytesize}B out=#{total_out}B #{::Kernel.format('%.2f', ms)}ms")
        $stderr.flush
      end
      invoke_effect(on_done)
    else
      emit_rpc_metric(self_name, target, op_id, "error", ms)
      invoke_cb1(on_err, err_msg || "unknown stream error")
    end
    nil
  end

  def browser_push(aud_kind, aud_key, frame_kind, route_key, payload)
    ep = parse_octo_addr("OCTO_PUSH_ADDR", "")
    return nil if ep.nil?

    sock = nil
    begin
      sock = connect_addr(ep, 5.0)
      ak = aud_key.to_s.encode(::Encoding::UTF_8).b
      rk = route_key.to_s.encode(::Encoding::UTF_8).b
      pl = to_bytes(payload)
      pkt = [aud_kind.to_i & 0xFF, ak.bytesize].pack("Cv") + ak +
            [frame_kind.to_i & 0xFF, rk.bytesize].pack("Cv") + rk +
            [pl.bytesize].pack(U32_LE_FMT) + pl
      write_all(sock, pkt)
    rescue ::StandardError
      nil
    ensure
      if sock && !sock.closed?
        begin
          sock.close
        rescue ::StandardError
          nil
        end
      end
    end
    nil
  end

  def par_run_two(a, b)
    parent_tls = snapshot_tls
    done_q = ::Thread::Queue.new
    err_b = nil

    @dispatch_pool.post do
      restore_tls(parent_tls)
      begin
        invoke_effect(b)
      rescue ::StandardError => exc
        err_b = exc
      ensure
        clear_tls
        done_q.push(true)
      end
    end

    err_a = nil
    begin
      restore_tls(parent_tls)
      invoke_effect(a)
    rescue ::StandardError => exc
      err_a = exc
    ensure
      restore_tls(parent_tls)
    end

    done_q.pop
    raise err_a if err_a
    raise err_b if err_b

    nil
  end

  def current_rss_bytes
    if ::File.readable?("/proc/self/status")
      begin
        ::File.foreach("/proc/self/status") do |line|
          if line.start_with?("VmRSS:")
            kb = line.split[1].to_i
            return kb * 1024 if kb > 0
          end
        end
      rescue ::StandardError
        nil
      end
    end
    begin
      out = ::IO.popen(["ps", "-o", "rss=", "-p", ::Process.pid.to_s], &:read)
      kb = out.to_s.strip.to_i
      kb > 0 ? kb * 1024 : 0
    rescue ::StandardError
      0
    end
  end

  def handle_conn(conn, handler, recycle, stop_flag)
    write_lock = ::Mutex.new
    active_lock = ::Mutex.new
    active = {}

    begin
      return unless server_handshake(conn)

      loop do
        break if stop_flag[0]

        begin
          req_id, op_id, raw_flags, _status, raw_payload = read_frame(conn)
        rescue ::StandardError
          break
        end

        flags, payload, trace_ctx = unpack_incoming_trace_payload(raw_flags, raw_payload)

        if flags == FLAG_SHM_NEGOTIATE
          ok = true
          write_lock.synchronize do
            begin
              write_frame(conn, 0, 0, FLAG_SHM_NEGOTIATE, 1, UDS_ONLY_BYTES)
            rescue ::StandardError
              ok = false
            end
          end
          break unless ok
          next
        end

        if flags == FLAG_CANCEL
          ar = active_lock.synchronize { active[req_id] }
          ar.cancel! if ar
          next
        end

        if flags == FLAG_STREAM_CREDIT
          if payload.bytesize >= 4
            credit = payload.byteslice(0, 4).unpack1(U32_LE_FMT)
            ar = active_lock.synchronize { active[req_id] }
            ar.add_credits(credit) if ar
          end
          next
        end

        if flags == FLAG_FORGET
          cev = CancelFlag.new
          resp = Responder.new(req_id, op_id, conn, write_lock, cev, noop: true)
          recycle.begin_req if recycle
          @dispatch_pool.post do
            restore_tls([trace_ctx, cev, 0, nil])
            begin
              handler.call(op_id).call(payload).call(resp).call
            rescue ::StandardError
              nil
            ensure
              clear_tls
              recycle.end_req(op_id) if recycle
            end
          end
          next
        end

        cev = CancelFlag.new
        on_done = -> {
          active_lock.synchronize { active.delete(req_id) }
          recycle.end_req(op_id) if recycle
        }
        resp = Responder.new(req_id, op_id, conn, write_lock, cev, noop: false, on_done: on_done)
        active_lock.synchronize { active[req_id] = resp }
        recycle.begin_req if recycle

        @dispatch_pool.post do
          restore_tls([trace_ctx, cev, 0, nil])
          begin
            handler.call(op_id).call(payload).call(resp).call
          rescue ::StandardError => exc
            resp.send_terminal(FLAG_UNARY, 1, exc.message.to_s.encode(::Encoding::UTF_8).b)
          ensure
            clear_tls
          end
        end
      end
    ensure
      remaining = active_lock.synchronize do
        vals = active.values
        active.clear
        vals
      end
      remaining.each(&:cancel!)
      begin
        conn.close unless conn.closed?
      rescue ::StandardError
        nil
      end
    end
  end

  def serve_uds(handler)
    ep = parse_octo_addr("OCTO_LISTEN", "OCTO_LISTEN_SOCK")
    raise ::RuntimeError, "OCTO_LISTEN is not set" if ep.nil?

    init_auto_shm_cfg
    set_default_auto_shm(ep[0] == :unix && auto_shm_enabled_env?)

    cleanup_path = nil
    if ep[0] == :unix
      cleanup_path = ep[1]
      begin
        ::File.unlink(cleanup_path)
      rescue ::SystemCallError
        nil
      end
      srv = ::UNIXServer.new(cleanup_path)
    else
      srv = ::TCPServer.new(ep[1], ep[2])
      srv.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_REUSEADDR, 1)
    end

    stop_flag = [false]
    stop_r, stop_w = ::IO.pipe
    wake_stop = -> {
      begin
        stop_w.write_nonblock(".") unless stop_w.closed?
      rescue ::IO::WaitWritable, ::IOError, ::Errno::EPIPE
        nil
      end
    }

    max_reqs = (::ENV["OCTO_MAX_REQUESTS"] || "0").to_i
    max_reqs = 0 if max_reqs < 0
    max_mem_mb = (::ENV["OCTO_MAX_MEMORY_MB"] || "0").to_i
    max_mem_mb = 0 if max_mem_mb < 0
    recycle = (max_reqs > 0 || max_mem_mb > 0) ? RecycleController.new(max_reqs, max_mem_mb, stop_flag, wake_stop) : nil

    prev_term = nil
    prev_int = nil
    begin
      prev_term = ::Signal.trap("TERM") do
        stop_flag[0] = true
        begin
          stop_w.write_nonblock(".")
        rescue ::StandardError
          nil
        end
      end
      prev_int = ::Signal.trap("INT") do
        stop_flag[0] = true
        begin
          stop_w.write_nonblock(".")
        rescue ::StandardError
          nil
        end
      end
    rescue ::StandardError
      nil
    end

    prev_loop = ::Thread.main[:rb_event_loop]
    octo_loop = OctoEventLoop.new.start_background
    ::Thread.main[:rb_event_loop] = octo_loop

    begin
      until stop_flag[0]
        begin
          rr, = ::IO.select([srv, stop_r])
        rescue ::Errno::EINTR
          next
        rescue ::IOError
          break
        end
        break if stop_flag[0]
        next if rr.nil?

        if rr.include?(stop_r)
          begin
            stop_r.read_nonblock(1024)
          rescue ::StandardError
            nil
          end
          break if stop_flag[0]
        end

        next unless rr.include?(srv)

        conn = begin
          srv.accept_nonblock(exception: false)
        rescue ::IOError, ::SystemCallError
          break if stop_flag[0]
          next
        end
        next if conn == :wait_readable || conn.nil?

        conn.sync = true
        if ep[0] == :tcp
          begin
            conn.setsockopt(::Socket::IPPROTO_TCP, ::Socket::TCP_NODELAY, 1)
          rescue ::StandardError
            nil
          end
        end
        ::Thread.new(conn) { |c| handle_conn(c, handler, recycle, stop_flag) }
      end
    ensure
      recycle.wait_drain(2.0) if recycle
      ::Thread.main[:rb_event_loop] = prev_loop
      octo_loop.stop_and_join
      begin
        srv.close unless srv.closed?
      rescue ::StandardError
        nil
      end
      begin
        stop_r.close unless stop_r.closed?
      rescue ::StandardError
        nil
      end
      begin
        stop_w.close unless stop_w.closed?
      rescue ::StandardError
        nil
      end
      begin
        ::Signal.trap("TERM", prev_term) if prev_term
        ::Signal.trap("INT", prev_int) if prev_int
      rescue ::StandardError
        nil
      end
      run_shutdown_hooks
      if cleanup_path
        begin
          ::File.unlink(cleanup_path)
        rescue ::SystemCallError
          nil
        end
      end
    end
    nil
  end
end

# -------------------------------------------------------------------
# Top-level idiomatic Ruby FFI exports matching Octo.Runtime.purs
# -------------------------------------------------------------------

def new_writer
  OctoRt::OctoWriter.new
end

def finish_writer(w)
  w.buf.dup
end

def write_u8(w, v)
  w.buf << (v.to_i & 0xFF)
  nil
end

def write_i32(w, v)
  w.buf << [OctoRt.i32(v)].pack(OctoRt::I32_LE_FMT)
  nil
end

def write_f64(w, v)
  w.buf << [v.to_f].pack(OctoRt::F64_LE_FMT)
  nil
end

def write_bool(w, v)
  w.buf << (v ? 1 : 0)
  nil
end

def write_string(w, s)
  raw = OctoRt.utf8_bytes(s)
  w.buf << [OctoRt.i32(raw.bytesize)].pack(OctoRt::I32_LE_FMT)
  w.buf << raw
  nil
end

def write_bytes(w, b)
  raw = OctoRt.to_bytes(b)
  n = raw.bytesize
  thresh = OctoRt.auto_shm_threshold
  if thresh > 0 && n >= thresh && OctoRt.auto_shm_allowed?
    path = OctoRt.write_auto_shm_file(raw)
    unless path.nil?
      pb = path.encode(::Encoding::UTF_8).b
      if pb.bytesize > 0 && pb.bytesize <= 4096
        w.buf << [OctoRt::AUTO_SHM_FLAG_BIT | pb.bytesize].pack(OctoRt::U32_LE_FMT)
        w.buf << pb
        w.buf << [n].pack(OctoRt::U32_LE_FMT)
        if OctoRt.trace_enabled?
          t = ::Thread.current
          t[OctoRt::TLS_LAST_AUTO_SHM_BYTES] = (t[OctoRt::TLS_LAST_AUTO_SHM_BYTES] || 0) + n
        end
        return nil
      end
    end
  end
  w.buf << [OctoRt.i32(n)].pack(OctoRt::I32_LE_FMT)
  w.buf << raw
  nil
end

def write_array_buffer_raw(w, b)
  write_bytes(w, b)
end

def new_reader(b)
  OctoRt::OctoReader.new(OctoRt.to_bytes(b))
end

def reader_enter_depth(r)
  r.depth += 1
  if r.depth > OctoRt::MAX_WIRE_DEPTH
    raise ::RuntimeError, "octopurs wire max recursion depth exceeded (#{OctoRt::MAX_WIRE_DEPTH})"
  end
  nil
end

def reader_leave_depth(r)
  r.depth -= 1 if r.depth > 0
  nil
end

def read_u8(r)
  r.take_byte
end

def read_i32(r)
  r.take(4).unpack1(OctoRt::I32_LE_FMT)
end

def read_f64(r)
  r.take(8).unpack1(OctoRt::F64_LE_FMT)
end

def read_bool(r)
  r.take_byte != 0
end

def read_string(r)
  n = r.take(4).unpack1(OctoRt::I32_LE_FMT)
  raise ::RuntimeError, "octopurs negative string length: #{n}" if n < 0
  return "" if n == 0

  r.take(n).force_encoding(::Encoding::UTF_8)
end

def read_bytes(r)
  hdr = r.take(4).unpack1(OctoRt::U32_LE_FMT)
  if (hdr & OctoRt::AUTO_SHM_FLAG_BIT) != 0
    plen = hdr & 0x7FFFFFFF
    if plen <= 0 || plen > 4096
      raise ::RuntimeError, "octopurs invalid auto-SHM path length: #{plen}"
    end
    path = r.take(plen).force_encoding(::Encoding::UTF_8)
    blen = r.take(4).unpack1(OctoRt::U32_LE_FMT)
    return OctoRt.read_and_unlink_auto_shm_file(path, blen)
  end
  n = OctoRt.i32(hdr)
  raise ::RuntimeError, "octopurs negative bytes length: #{n}" if n < 0

  r.take(n)
end

def read_array_buffer_raw(r)
  read_bytes(r)
end

def bytes_from_utf8(s)
  OctoRt.utf8_bytes(s)
end

def bytes_to_utf8(b)
  OctoRt.to_bytes(b).dup.force_encoding(::Encoding::UTF_8).scrub("\uFFFD")
end

def bytes_from_hex(s)
  clean = s.is_a?(::String) ? s.strip : OctoRt.to_bytes(s).strip
  clean = clean.byteslice(0, clean.bytesize - 1) if clean.bytesize.odd?
  clean.empty? ? OctoRt::EMPTY_BYTES : [clean].pack("H*").b
end

def bytes_to_hex(b)
  OctoRt.to_bytes(b).unpack1("H*").force_encoding(::Encoding::UTF_8)
end

def bytes_length(b)
  OctoRt.to_bytes(b).bytesize
end

def bytes_concat(a, b)
  OctoRt.to_bytes(a) + OctoRt.to_bytes(b)
end

def shm_write_impl(b)
  raw = OctoRt.to_bytes(b)
  seq = OctoRt.next_seq
  path = ::File.join(OctoRt.octo_shm_dir, "shm-rb-#{::Process.pid}-#{seq}.bin")
  ::File.binwrite(path, raw)
  { "path" => path, "byteLen" => raw.bytesize }
end

def shm_read_impl(ref)
  blen = ref["byteLen"].to_i
  return OctoRt::EMPTY_BYTES if blen <= 0

  ::File.binread(ref["path"], blen) || OctoRt::EMPTY_BYTES
end

def shm_unlink_impl(ref)
  p = ref["path"]
  if p && !p.empty?
    begin
      ::File.unlink(p)
    rescue ::SystemCallError
      nil
    end
  end
  nil
end

def get_http_context_impl
  ::Thread.current[OctoRt::TLS_HTTP_CTX] || OctoRt.empty_http_context
end

def set_browser_auth_token_impl(_tok)
  nil
end

def bind_client_user_impl(_uid)
  nil
end

def join_client_topic_impl(_topic)
  nil
end

def leave_client_topic_impl(_topic)
  nil
end

def browser_push_impl(aud_kind, aud_key, frame_kind, route_key, payload)
  OctoRt.browser_push(aud_kind, aud_key, frame_kind, route_key, payload)
end

def register_browser_push_impl(_push_id, _handler)
  nil
end

def subscribe_channel_impl(_chan, _handler)
  0
end

def unsubscribe_channel_impl(_sub_id)
  nil
end

def reply_ok(r, payload)
  r.send_terminal(OctoRt::FLAG_UNARY, 0, OctoRt.to_bytes(payload))
  nil
end

def reply_err(r, msg)
  raw = msg.is_a?(::String) ? msg.encode(::Encoding::UTF_8).b : OctoRt.to_bytes(msg)
  r.send_terminal(OctoRt::FLAG_UNARY, 1, raw)
  nil
end

def send_stream_chunk(r, payload)
  r.send_chunk(OctoRt.to_bytes(payload))
  nil
end

def send_stream_end(r)
  r.send_terminal(OctoRt::FLAG_STREAM_END, 0, OctoRt::EMPTY_BYTES)
  nil
end

def call_uds_impl(target, op_id, site, payload, on_err, on_ok)
  OctoRt.call_uds(target, op_id, site, payload, on_err, on_ok)
end

def call_forget_uds_impl(target, op_id, site, payload, on_err, on_done)
  OctoRt.call_forget_uds(target, op_id, site, payload, on_err, on_done)
end

def call_stream_uds_impl(target, op_id, site, payload, on_chunk, on_err, on_done)
  OctoRt.call_stream_uds(target, op_id, site, payload, on_chunk, on_err, on_done)
end

def serve_uds_impl(handler)
  OctoRt.serve_uds(handler)
end

def serve_public_http_impl(_handler)
  raise ::RuntimeError, "@Ruby is not a public HTTP gateway"
end

def dispatch_embedded_impl(_handler, _op_id, _payload)
  raise ::RuntimeError, "dispatchEmbeddedImpl is only supported on embeddable --lib targets"
end

def dispatch_embedded_stream_impl(_handler, _op_id, _payload, _on_chunk)
  raise ::RuntimeError, "dispatchEmbeddedStreamImpl is only supported on embeddable --lib targets"
end

def register_shutdown_hook(hook)
  OctoRt.register_shutdown_hook(hook)
end

def new_par_latch(n)
  OctoRt::ParLatch.new(n)
end

def count_down_par_latch(latch)
  latch.count_down
end

def par_run_two(a, b)
  OctoRt.par_run_two(a, b)
end

def is_cancelled_impl
  ev = ::Thread.current[OctoRt::TLS_CANCEL_EV]
  !ev.nil? && ev.set?
end

def push_timeout_ms(ms)
  t = ::Thread.current
  prev = t[OctoRt::TLS_TIMEOUT_MS] || 0
  t[OctoRt::TLS_TIMEOUT_MS] = ms.to_i
  prev
end

def pop_timeout_ms(prev)
  v = prev.to_i
  ::Thread.current[OctoRt::TLS_TIMEOUT_MS] = v > 0 ? v : 0
  nil
end

def get_timeout_ms
  (::Thread.current[OctoRt::TLS_TIMEOUT_MS] || 0).to_i
end

def run_with_timeout_ms(ms, action)
  t = ::Thread.current
  prev = t[OctoRt::TLS_TIMEOUT_MS] || 0
  v = ms.to_i
  t[OctoRt::TLS_TIMEOUT_MS] = v > 0 ? v : 0
  begin
    OctoRt.invoke_effect(action)
  ensure
    t[OctoRt::TLS_TIMEOUT_MS] = prev
  end
  nil
end

def push_auto_shm_for_target(target)
  OctoRt.push_auto_shm_for_target(target)
end

def pop_auto_shm(prev)
  OctoRt.pop_auto_shm(prev)
end
