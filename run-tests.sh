#!/bin/zsh
# Runs the interop and attack suites in parallel. Pass suite names to run only those.
cd "${0:a:h}"; [[ -f .toolchain/env.sh ]] && . .toolchain/env.sh; : ${GRADLE_USER_HOME:=$HOME/.gradle}; setopt null_glob
BC=("$GRADLE_USER_HOME"/caches/modules-2/files-2.1/org.bouncycastle/bcprov-jdk18on/1.87/*/bcprov-jdk18on-1.87.jar)
KT=("$GRADLE_USER_HOME"/caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-stdlib/2.4.21/*/kotlin-stdlib-2.4.21.jar)
CP="android/core/build/classes/kotlin/main:android/core/build/classes/kotlin/harness:$BC[1]:$KT[1]"
L=$(mktemp -d); S=($@); (( $#S )) || S=(handshake records clipboard files hostile pairing app handshake-bt records-bt clipboard-bt hostile-bt pairing-bt)
for s in $S; do T=mac/.build/debug/tandem-peer; [[ $s == app ]] && T=mac/.build/TandemTest.app
  java -cp "$CP" HarnessKt $s $T > $L/$s.log 2>&1 & done; wait
[[ -n $VERBOSE ]] && cat $L/*.log; grep -hE '^(FAIL|RESULT|Exception|\s+at Harness)' $L/*.log; rm -r $L
