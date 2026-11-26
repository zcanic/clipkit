#!/bin/zsh
# 双击打开声效试听页（起一个只在本机能访问的小服务器，再用默认浏览器打开）
cd "$(dirname "$0")"
PORT=8765
if ! lsof -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
  nohup python3 -m http.server $PORT --bind 127.0.0.1 >/dev/null 2>&1 &
  sleep 0.6
fi
open "http://localhost:$PORT/试听.html"
