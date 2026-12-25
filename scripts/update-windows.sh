#!/usr/bin/env bash
# scripts/update-windows.sh
# Git Bash wrapper: pulls the latest code, then runs update-windows.ps1
# (downloads the latest CI build into ../LocalRoll-app and starts it).
#   cd /c/Users/lixue/Projects/localroll && bash scripts/update-windows.sh
# GitHub not reached: tried 3 times, then said plainly.

no_network() {
  echo ""
  echo "✕ 现在连不上 GitHub（已经试了 3 次）。Keepnear 没有改动，过一会儿再运行一次。"
  echo "  如果是酒店、机场的 Wi-Fi，先用浏览器打开任意网页，看看要不要登录。"
  exit 1
}

# In one function: read whole before the pull may replace this very file.
main() {
  cd "$(dirname "$0")/.." || exit 1
  local n out code
  for n in 1 2 3; do
    out=$(LC_ALL=C git pull --ff-only 2>&1)
    code=$?
    echo "$out"
    [ $code -eq 0 ] && break
    case "$out" in
      *"Could not resolve"*|*"unable to access"*|*"timed out"*|*"onnection was reset"*|*"onnection reset"*|*"early EOF"*|*"hung up"*|*"RPC failed"*) ;;
      *)
        echo ""
        echo "✕ 拉取代码没有成功，原因见上面几行。Keepnear 没有改动。把这些字发给 Claude 就行。"
        exit 1 ;;
    esac
    [ $n -eq 3 ] && no_network
    echo "… 连不上 GitHub，5 秒后再试（第 $((n + 1)) 次，共 3 次）"
    sleep 5
  done

  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$PWD/scripts/update-windows.ps1")" "$@"
  code=$?
  case $code in
    0) echo ""; echo "✓ 更新完成，Keepnear 会自己打开。" ;;
    21) no_network ;;
    22) echo ""; echo "✕ 这台电脑还没有登录 GitHub。Keepnear 没有改动。运行一次：gh auth login ，然后再更新。" ;;
    *) echo ""; echo "✕ 更新没有完成，原因见上面几行。把这些字发给 Claude 就行。" ;;
  esac
  exit $code
}
main "$@"
