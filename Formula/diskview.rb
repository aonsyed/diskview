# Homebrew builds diskview from source with this formula, and this
# repository is its tap; see "Build from source" in the README. The release
# workflow points `url` and `sha256` at each new tag, after `homepage`.
class Diskview < Formula
  desc "Treemap UI for du, about 10x faster"
  homepage "https://github.com/calvinalkan/diskview"
  url "https://github.com/calvinalkan/diskview/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "d43f9b2fee753044068e54792f69cb01dd79de3c419287fa261bc0adc3a844a7"
  license "MIT"
  head "https://github.com/calvinalkan/diskview.git", branch: "master"

  depends_on "zig@0.16" => :build

  # diskview has no dependencies to download.
  deny_network_access!

  def install
    # Not `*std_zig_args`: it passes `--release` and `-Doptimize`, which
    # build.zig refuses, as `zig build release` has one fixed profile.
    system "zig", "build", "release", "--prefix", prefix
  end

  test do
    assert_match "a treemap UI for du", shell_output("#{bin}/diskview --help")
  end
end
