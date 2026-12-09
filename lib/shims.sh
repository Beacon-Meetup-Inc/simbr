#!/usr/bin/env bash
# Simbr — PATH shim generation. Each shim is a tiny wrapper that forwards its
# invocation to the Mac via `simbr exec`. Putting $MB_HOME/shims first on PATH
# makes `xcodebuild`, `pod`, etc. transparently run on the remote Mac.

mb_install_shims() {
  local dir="$MB_HOME/shims"; mkdir -p "$dir"
  local bin="$MB_ROOT/bin/simbr"
  local tools; tools="$(cfg_user_or shims.remote_tools "")"
  [ -n "$tools" ] || die "config missing shims.remote_tools"
  local t count=0
  for t in $tools; do
    case "$t" in
      ''|.|..|.*|*[!A-Za-z0-9._-]*) die "unsafe shims.remote_tools entry '$t' (must match [A-Za-z0-9._-]+)" ;;
    esac
    cat > "$dir/$t" <<EOF
#!/usr/bin/env bash
# Simbr shim for '$t' — forwards to the remote Mac. Generated; do not edit.
exec $(printf '%q' "$bin") exec $(printf '%q' "$t") "\$@"
EOF
    chmod +x "$dir/$t"
    count=$((count+1))
  done
  info "installed $count shims in $dir"
  printf '\nAdd this to your shell rc (e.g. ~/.bashrc) so Apple tools run on the Mac:\n\n'
  printf '    export PATH="%s:$PATH"\n\n' "$dir"
}

mb_uninstall_shims() { rm -rf "$MB_HOME/shims" && info "removed $MB_HOME/shims"; }
