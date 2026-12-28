#!/bin/zsh
# Prints the version and build number, for example "1.5 6". Every commit gets the next one, for both apps.
# TANDEM_BUILD=<number> overrides it, to try an update before committing.
cd "${0:a:h}"
b=${TANDEM_BUILD:-$(( $(git rev-list --count HEAD) + 4 ))}   # 1.4 (build 5) was the first commit
echo "1.$(( b - 1 )) $b"
