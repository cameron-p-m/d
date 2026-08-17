# Ensure ~/.d/bin exists
mkdir -p ~/.d/bin

# Replace the binary via copy + rename rather than overwriting in place:
# rewriting the same inode leaves macOS's kernel-cached code signature for
# that vnode stale, and the next launch dies with SIGKILL (Code Signature
# Invalid). A rename installs a fresh inode atomically, and any running
# d daemon keeps its old mapped image until it exits.
cp -f ./zig-out/bin/d ~/.d/d.new
mv -f ~/.d/d.new ~/.d/d

# Copy env script to ~/.d/bin, overwrite if it already exists
cp -f ./scripts/env.sh ~/.d/bin/

# Add sourcing of env script to ~/.zshrc if not already present
grep -qxF 'source ~/.d/bin/env.sh' ~/.zshrc || echo 'source ~/.d/bin/env.sh' >> ~/.zshrc
