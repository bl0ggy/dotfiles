# Homebrew's llvm: use the most recent installed version, from any llvm or
# llvm@N keg (e.g. /opt/homebrew/Cellar/llvm@22/22.1.8/bin/clang).
() {
    local -A dirs
    local clang version
    for clang in /opt/homebrew/Cellar/llvm{,@*}/*/bin/clang(N-*); do
        version=${clang:h:h:t}      # e.g. 23.1.7_1
        dirs[$version]=${clang:h}
    done
    if (( ${#dirs} == 0 )); then
        echo "\e[31mHomebrew llvm not found (brew install llvm)\e[0m"
        return
    fi
    # Numeric, descending sort: 23.1.7_1 before 22.1.8 before 9.0.1.
    local latest=${${(nO)${(k)dirs}}[1]}
    PATH="${dirs[$latest]}${PATH:+:${PATH}}"
    export PATH
    export CC=clang
    export CXX=clang++
}
