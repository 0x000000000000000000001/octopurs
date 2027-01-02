class Octopurs < Formula
  desc "Multi-tier polyglot PureScript compiler and PID 1 supervisor (Go, Rust, JS, PHP, Erlang, Python, Java, .NET, Ruby, Browser, WGSL)"
  homepage "https://github.com/0x000000000000000000001/octopurs"
  version "0.14.0"
  license "MIT"

  on_macos do
    if Hardware::CPU.arm?
      url "https://github.com/0x000000000000000000001/octopurs/releases/download/v#{version}/octopurs-#{version}-darwin-arm64-portable.tar.gz"
      sha256 "REPLACE_WITH_DARWIN_ARM64_SHA256"
    else
      url "https://github.com/0x000000000000000000001/octopurs/releases/download/v#{version}/octopurs-#{version}-darwin-amd64-portable.tar.gz"
      sha256 "REPLACE_WITH_DARWIN_AMD64_SHA256"
    end
  end

  on_linux do
    if Hardware::CPU.arm?
      url "https://github.com/0x000000000000000000001/octopurs/releases/download/v#{version}/octopurs-#{version}-linux-arm64-portable.tar.gz"
      sha256 "REPLACE_WITH_LINUX_ARM64_SHA256"
    else
      url "https://github.com/0x000000000000000000001/octopurs/releases/download/v#{version}/octopurs-#{version}-linux-amd64-portable.tar.gz"
      sha256 "REPLACE_WITH_LINUX_AMD64_SHA256"
    end
  end

  depends_on "node"

  def install
    libexec.install Dir["*"]
    bin.install_symlink libexec/"bin/octopurs"
  end

  test do
    output = shell_output("#{bin}/octopurs doctor")
    assert_match "Doctor status: OK", output
  end
end
