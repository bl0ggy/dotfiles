clangBase="/opt/homebrew/Cellar/llvm"
clangDir=""
if ! [ -d "$clangBase" ]; then
    echo "\e[31mNo Clang version is installed\e[0m"
else
    clangVersion="21.1.5"
    clangDir="$clangBase/$clangVersion/bin"
    if ! [ -f "$clangDir/clang" ]; then
        usedClangVersion=""
        echo "\e[31mClang $clangVersion not found, update .zshrc\e[0m"
        echo "Existing versions in $clangBase:"
        for dir in $clangBase/*/(N); do # list directories in the form "/tmp/dirname/"
            dir=${dir%*/}            # remove the trailing "/"
            echo "  - ${dir##*/}"    # print everything after the final "/"
            usedClangVersion=${dir##*/}
        done
        if [ -n "$usedClangVersion" ]; then
            echo "\e[33mUsing $usedClangVersion\e[0m"
            clangDir="$clangBase/$usedClangVersion/bin"
        fi
    fi
fi
if [ -n "$clangDir" ] && [ -d "$clangDir" ]; then
    PATH="$clangDir${PATH:+:${PATH}}"
    export PATH
    export CC=clang
    export CXX=clang++
fi
