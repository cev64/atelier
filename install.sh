#!/bin/zsh
# Install / update Atelier: mflux runtime, local server, and the Mac app. Safe to re-run.
set -e
here="${0:A:h}"

# 1. mflux (MLX image models) as an isolated uv tool
if [[ ! -x ~/.local/share/uv/tools/mflux/bin/python ]]; then
  /opt/homebrew/bin/uv tool install --python 3.13 mflux
fi

# 2. Folders
mkdir -p ~/Atelier/Models/hub ~/Atelier/Models/custom ~/Atelier/Images ~/Library/Logs/Atelier ~/.local/share/atelier

# 3. Server (restart it if it's running so the new copy takes effect)
cp "$here/server/atelier_server.py" ~/.local/share/atelier/server.py
if curl -sf -m1 http://127.0.0.1:7861/health >/dev/null; then
  curl -s -XPOST http://127.0.0.1:7861/shutdown >/dev/null || true
  while curl -sf -m1 http://127.0.0.1:7861/health >/dev/null; do sleep 0.5; done
  echo "Stopped the running server; Atelier will start the new one on launch."
fi

# 4. App → ~/Applications/Atelier.app
"$here/app/build_app.sh"

echo "Installed. Open Atelier from ~/Applications (or Spotlight)."
