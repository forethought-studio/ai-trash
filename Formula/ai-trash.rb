class AiTrash < Formula
  desc "Transparent rm/rmdir replacement that routes files to a recoverable trash"
  homepage "https://github.com/forethought-studio/ai-trash"
  url "https://github.com/forethought-studio/ai-trash/archive/refs/tags/v1.6.28.tar.gz"
  sha256 "6172c88b763524776bc3f8d19b574be97de6a921db045a3dde4edd1ab010d25b"
  license "MIT"

  # macOS only — relies on xattr, launchctl, and macOS Trash conventions
  depends_on :macos

  def install
    bin.install "ai-trash-lib.sh"
    system "bash", "scripts/build-mover.sh", "ai-trash-move"
    bin.install "ai-trash-move"
    bin.install "rm_wrapper.sh"
    bin.install "git_wrapper.sh"
    bin.install "find_wrapper.sh"
    bin.install "rsync_wrapper.sh"
    bin.install "ai-trash-cleanup"
    bin.install "ai-trash"

    # On-demand diagnostic: detects another command wrapper shadowing ours on
    # PATH (which can re-introduce the wrapper-recursion spin). Not scheduled.
    bin.install "scripts/check-path-shadows.sh"

    # Intercept commands by symlinking into Homebrew's bin, which should
    # appear before /bin in PATH after `brew shellenv` is sourced.
    bin.install_symlink "rm_wrapper.sh" => "rm"
    bin.install_symlink "rm_wrapper.sh" => "rmdir"
    bin.install_symlink "rm_wrapper.sh" => "unlink"
    bin.install_symlink "git_wrapper.sh" => "git"
    bin.install_symlink "find_wrapper.sh" => "find"
    bin.install_symlink "rsync_wrapper.sh" => "rsync"
  end

  service do
    run [opt_bin/"ai-trash-cleanup"]
    run_type :interval
    interval 21600 # every 6 hours
    log_path var/"log/ai-trash-cleanup.log"
    error_log_path var/"log/ai-trash-cleanup.log"
  end

  def caveats
    <<~EOS
      ai-trash intercepts protected commands by placing wrappers earlier in PATH.
      Make sure Homebrew's bin comes before /bin in your PATH:

        export PATH="#{HOMEBREW_PREFIX}/bin:$PATH"

      After installing, enable the cleanup service (purges items >30 days old):

        brew services start ai-trash

      To verify the override is active:

        which rm   # should show #{opt_bin}/rm
        which rsync # should show #{opt_bin}/rsync

      If another tool also wraps rm/git/find/rsync, the wrappers can conflict.
      Check for that anytime (read-only, changes nothing):

        #{opt_bin}/check-path-shadows.sh
    EOS
  end

  test do
    assert_match(/^ai-trash \d+\.\d+\.\d+$/, shell_output("#{bin}/ai-trash version"))
  end
end
