# rev-parse --parseopt and instaweb (git's own shell script, run against $G).
parseopt_spec='git x [options] <args>
--
l,local        only bind on 127.0.0.1
p,port=        the port to bind to
b,browser?path optional arg
s,secret*      hidden
v!             no neg
longonly       a long one
 Group Header
d,httpd=h-int  with hint'
n=0
while IFS= read -r line; do
    n=$((n + 1))
    for pre in "" "--keep-dashdash" "--stuck-long" "--stop-at-non-option"; do
        t "instaweb.parseopt-$n${pre:+-${pre#--}}" exact 'spec='"'''$parseopt_spec'''"'
            echo "$spec" | $G rev-parse --parseopt '"$pre"' -- '"$line"'; echo "rc=$?"'
    done
done <<'EOF2'
-h
-l -p 80 file
--port=3 -- z
--port 3 a b
-lp80
--no-local --local
--loc
--bro
--browser=x -b
-bfoo
-s
-v
--no-v
--bogus
-z
-p
--port
--httpd=a -d b
a -l b
-- a -l
a --
-l -- -l
EOF2
for args in --bogus --stop "--start -d nonexistent-httpd" "--start -l -p 4999 -d nonexistent-httpd"; do
    t "instaweb.run-${args// /_}" exact 'git init -q && git commit -q --allow-empty -m x &&
        $G instaweb '"$args"' 2>&1; echo "rc=$?"; ls .git/gitweb | sort'
done
