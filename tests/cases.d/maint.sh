t maint.human exact '
 git init -q && echo foo | git hash-object -w --stdin &&
 $G count-objects -H && $G count-objects -Hv
'
