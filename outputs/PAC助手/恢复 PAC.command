#!/bin/zsh
cd -- "${0:A:h}" || exit 1
if [[ -x /opt/miniconda3/bin/python3 ]]; then
  pac_python=/opt/miniconda3/bin/python3
else
  pac_python=$(command -v python3)
fi
if [[ -z "$pac_python" ]]; then
  print "未找到 Python 3，请先安装或配置已有 Python。"
else
  "$pac_python" ./pac-helper.py restore-pac
fi
print ""
read "?按回车关闭此窗口…"
