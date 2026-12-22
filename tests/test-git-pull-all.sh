#!/usr/bin/env bash
#
# test-git-pull-all.sh — exercises git-pull-all against real repositories built
# in a mktemp dir. Self-contained; safe to run as-is. An argument names the
# shell to run the script with: `test-git-pull-all.sh /bin/dash`.
#
# Covers each porcelain flag, names a shell could mangle, stdout and stderr,
# exit statuses, configuration and environment, and nested repositories and
# submodules.

set -uo pipefail

script=$(cd "$(dirname "$0")/.." && pwd)/roles/git_commands/files/git-pull-all
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
cd "$tmp" || exit 1

mkdir bin home remotes template
{ printf '#!%s\n' "${1:-/bin/sh}"; sed 1d "$script"; } > bin/git-pull-all
chmod +x bin/git-pull-all
export PATH="$tmp/bin:$PATH" HOME="$tmp/home" LC_ALL=C GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
unset XDG_CONFIG_HOME GIT_CONFIG_GLOBAL
# Run from a Git hook, these would point the fixtures at the hook's repository.
# shellcheck disable=SC2046 # one name per word
unset $(git rev-parse --local-env-vars)

pass=0
fail=0
expect() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1)); printf '  ok   %s\n' "$1"
    else
        fail=$((fail + 1)); printf '  FAIL %s\n       want: %s\n       got:  %s\n' "$1" "$2" "$3"
    fi
}

# A clone named $1 under template/, one commit behind its origin.
behind() {
    local origin="$tmp/remotes/$1.git" clone="template/$1"
    git init --quiet --bare "$origin"
    git --git-dir="$origin" symbolic-ref HEAD refs/heads/main
    git init --quiet "$clone"
    git -C "$clone" symbolic-ref HEAD refs/heads/main
    echo 1 > "$clone/f"; echo 1 > "$clone/g"
    git -C "$clone" add .
    git -C "$clone" commit --quiet -m 1
    git -C "$clone" remote add origin "$origin"
    git -C "$clone" push --quiet -u origin main > /dev/null
    git clone --quiet "$origin" ahead
    echo 2 > ahead/f
    git -C ahead commit --quiet -am 2
    git -C ahead push --quiet origin main
    rm -rf ahead
}

# Every case starts from a fresh copy of template/ in w/.
fresh() { rm -rf w; cp -R template w; }
# "<flag>|<path>" for each porcelain line, sorted, comma-separated.
flags() { sed -E 's/^(.) [0-9a-f]+ [0-9a-f]+ /\1|/' | sort | tr '\n' ','; }
pulling() { grep '^Pulling' | tr '\n' ','; }

# shellcheck disable=SC2016 # literal on purpose
odd='c\n $d'
for name in a -b "$odd" clash dirty diverged gone detached nomerge unborn .hidden; do
    behind "$name"
done
echo x > template/clash/f
echo x > template/dirty/g
echo x > template/diverged/h
git -C template/diverged add h
git -C template/diverged commit --quiet -m local
mv remotes/gone.git remotes/moved.git
git -C template/detached checkout --quiet --detach
git -C template/nomerge branch --quiet --unset-upstream
git -C template/unborn update-ref -d HEAD
git -C template/unborn rm -rfq --cached .
rm template/unborn/f template/unborn/g
mkdir template/plain template/broken
echo 'gitdir: /nowhere' > template/broken/.git
ln -s a template/link

fresh
got=$(git pull-all --ff-only --porcelain w 2> err | flags)
expect 'porcelain: a flag for every outcome' \
    " |w/-b, |w/.hidden, |w/a, |w/$odd, |w/dirty,!|w/broken,!|w/clash,!|w/diverged,!|w/gone,*|w/unborn,-|w/detached,-|w/nomerge," "$got"
expect 'an error line for each failure' 4 "$(grep -c '^error: could not pull' err)"

fresh
got=$(cd w && git pull-all --rebase --porcelain -- -b diverged "$odd/" 2> /dev/null | flags)
expect '--rebase, and names after --' " |-b, |$odd,+|diverged," "$got"

fresh
got=$(cd w && git pull-all 2> ../err | pulling)
expect 'headings go to stdout' \
    "Pulling -b,Pulling a,Pulling $odd,Pulling clash,Pulling dirty,Pulling diverged,Pulling gone,Pulling unborn,Pulling .hidden," "$got"
expect 'skips are warnings on stderr' 2 "$(grep -c '^warning: skipping' err)"

fresh
got=$(git pull-all --quiet w/a w/dirty w/detached 2>&1); status=$?
expect '--quiet is silent on success' '0|' "$status|$got"
expect '--quiet still pulls' 2 "$(cat w/a/f)"
expect 'local changes are kept' x "$(cat w/dirty/g)"

expect '-z ends the entry with NUL' 1 "$(git pull-all -z w/a | tr -cd '\000' | wc -c | tr -d ' ')"
expect 'up to date' '=|w/a,' "$(git pull-all --porcelain w/a | flags)"

git pull-all w > /dev/null 2>&1;      expect 'exit status: a pull failed' 1 $?
git pull-all missing 2> /dev/null;    expect 'exit status: no such directory' 128 $?
git pull-all w/plain 2> /dev/null;    expect 'exit status: no repositories' 128 $?
git pull-all --bogus > /dev/null 2>&1; expect 'exit status: usage error' 129 $?
git pull -h > /dev/null 2>&1; want=$?
git pull-all -h > /dev/null 2>&1;     expect 'exit status: -h is as in git pull' $want $?

fresh
got=$(GIT_DIR=/nowhere git -c pull.rebase=true pull-all --porcelain w/diverged 2> /dev/null | flags)
expect 'heeds git -c, ignores an inherited GIT_DIR' '+|w/diverged,' "$got"

behind outer; behind inner; behind sub
mv template/inner template/outer/inner
git -C template/outer pull --quiet --ff-only
git -C template/outer -c protocol.file.allow=always submodule --quiet add "$tmp/remotes/sub.git" sub 2> /dev/null
git -C template/outer commit --quiet -m sub
git -C template/outer push --quiet
git -C template/outer/sub reset --quiet --hard HEAD~1
fresh
got=$(git pull-all --porcelain w/outer 2>&1 | flags)
expect 'nested repositories are pulled, submodules left' ' |w/outer/inner,=|w/outer,' "$got"
got=$(cd w/outer && git pull-all 2> /dev/null | pulling)
expect 'the outer repository comes first' 'Pulling .,Pulling inner,' "$got"
got=$(git pull-all --porcelain w/outer/sub 2>&1 | flags)
expect 'a submodule given by name is pulled' ' |w/outer/sub,' "$got"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
