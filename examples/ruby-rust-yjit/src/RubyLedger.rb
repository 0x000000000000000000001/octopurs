# frozen_string_literal: true

require "digest"

HAS_BIGDECIMAL = begin
  require "bigdecimal"
  true
rescue ::LoadError
  false
end

def ruby_runtime_info
  yjit = defined?(::RubyVM::YJIT) && ::RubyVM::YJIT.enabled?
  "Ruby #{::RUBY_VERSION} (YJIT=#{yjit ? 'on' : 'off'})"
end

def net_amount_cents(gross_cents, tax_rate_pct)
  if HAS_BIGDECIMAL
    gross = ::Kernel.BigDecimal(gross_cents.to_s)
    rate = ::Kernel.BigDecimal(tax_rate_pct.to_s)
    multiplier = ::Kernel.BigDecimal("1") + (rate / ::Kernel.BigDecimal("100"))
    (gross * multiplier).round(0, ::BigDecimal::ROUND_HALF_EVEN).to_i
  else
    gross = ::Kernel.Rational(gross_cents.to_i, 1)
    rate = ::Kernel.Rational(tax_rate_pct.to_s)
    (gross * (1 + rate / 100)).round(0, half: :even).to_i
  end
end

def sha256_hex(data)
  raw = data.is_a?(::String) ? data.b : data.to_s.b
  ::Digest::SHA256.hexdigest(raw)
end
