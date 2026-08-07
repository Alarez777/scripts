#!/bin/bash
find /tmp -type f -atime +1 -exec rm -f {} \;
