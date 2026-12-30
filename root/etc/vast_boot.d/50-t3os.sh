#!/bin/bash
# The boot script sources this file, so never exit here.
/usr/local/sbin/t3os-boot || echo "t3os: boot setup failed, see the lines above"
