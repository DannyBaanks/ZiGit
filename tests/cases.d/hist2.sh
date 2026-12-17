# F11 history. Git creates the fixtures, including the uncommitted edits.
hist2_fixture='
git init -q &&
printf "first()\n  alpha\n  beta\n\nsecond()\n  gamma\n" >f &&
git add f && git commit -qm initial &&
sed -i "2s/alpha/alpha new/;6s/gamma/gamma new/" f &&
GIT_AUTHOR_NAME=B git commit -qam edited'
for hist2_option in default long terse classic porcelain lines incremental reverse root ranges function regex config ignore whitespace; do
    case $hist2_option in
        default) hist2_cmd="blame f" ;;
        long) hist2_cmd="blame -lenft HEAD -- f" ;;
        terse) hist2_cmd="blame -s -L1,2 -L4,+2 f" ;;
        classic) hist2_cmd="annotate f HEAD~" ;;
        porcelain) hist2_cmd="blame -p f" ;;
        lines) hist2_cmd="blame --line-porcelain f" ;;
        incremental) hist2_cmd="blame --incremental f" ;;
        reverse) hist2_cmd="blame --reverse HEAD~..HEAD f" ;;
        root) hist2_cmd="blame -c --root --abbrev=13 f" ;;
        ranges) hist2_cmd="blame -L 5,-2 -L1,2 -L3,4 f" ;;
        function) hist2_cmd="blame -L:first f" ;;
        regex) hist2_cmd="blame -L /alpha/,/second/ f" ;;
        config) hist2_cmd="-c blame.date=short -c blame.showEmail=true -c blame.blankBoundary=true blame f" ;;
        ignore) hist2_cmd="-c blame.markIgnoredLines=true blame --ignore-rev HEAD f" ;;
        whitespace) hist2_cmd="blame -w --abbrev=9 ^HEAD f" ;;
    esac
    t "hist2.blame.$hist2_option" exact "$hist2_fixture && \$G $hist2_cmd"
done
t hist2.blame.file exact "$hist2_fixture"' &&
git rev-parse HEAD >ignore && echo "# comment" >>ignore &&
$G blame --ignore-revs-file ignore -p f
'
t hist2.blame.rename exact "$hist2_fixture"' &&
git mv f renamed && git commit -qm rename &&
$G blame renamed && $G blame --porcelain renamed
'
t hist2.blame.move exact "$hist2_fixture"' &&
sed -n "5,6p;1,4w temp" f >part && cat part temp >f && git commit -qam move &&
$G blame -M1 -n f
'
t hist2.blame.copy exact "$hist2_fixture"' &&
cp f copy && git add copy && git commit -qm copied &&
$G blame -C -C1 -fn copy
'
t hist2.blame.working exact "$hist2_fixture"' &&
echo changed >>f && $G blame -s f
'
t hist2.blame.space exact "$hist2_fixture"' &&
sed -i "s/  /    /" f && git commit -qam indentation && $G blame -w f
'
t hist2.blame.range-error exact "$hist2_fixture"' && $G blame -L7 f'
t hist2.blame.ignore-error exact "$hist2_fixture"' && $G blame --ignore-rev BAD f'
t hist2.blame.sha256 exact '
git init -q --object-format=sha256 && printf incomplete >f && git add f && git commit -qm root &&
$G blame -l f && $G annotate f && $G blame -p f
'
