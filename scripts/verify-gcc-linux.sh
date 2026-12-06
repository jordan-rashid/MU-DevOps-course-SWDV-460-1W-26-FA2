#!/bin/bash
# GCC Part 1, steps 1-2: run on the RedHat instance, then take a screenshot of the terminal.
#   ssh -i keys/redhat-key.pem ec2-user@<RedHat public IP>
#   ./verify-gcc.sh
echo "===== SWDV 460 - gcc on RedHat ($(hostname), $(date)) ====="
cat /etc/redhat-release
echo
echo '$ which gcc g++ make'
which gcc g++ make
echo
echo '$ gcc --version'
gcc --version
echo '$ rpm -q gcc gcc-c++ libxml2-devel'
rpm -q gcc gcc-c++ libxml2-devel
APP_DIR=$(find "$HOME" -maxdepth 2 -name Makefile -path '*SWDV*' -printf '%h\n' 2>/dev/null | head -1)
if [ -n "$APP_DIR" ]; then
  echo
  echo "===== GCC Part 2-3: build and run xmlbooks with the makefile ($APP_DIR) ====="
  cd "$APP_DIR" && make clean && make && ./build/xmlbooks data/catalog.xml
fi
