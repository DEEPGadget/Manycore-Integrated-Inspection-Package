# Convert terminal updates to plain text without changing ordinary LF records.
format_report_log() {
    LC_ALL=C awk '
        {
            original=$0
            gsub(/\033\[[0-?]*[ -/]*[@-~]/, "")
            gsub(/\033\][^\007\033]*(\007|\033\\)/, "")
            sub(/\r+$/, "")
            sub(/^\r+/, "")
            gsub(/\r+/, "\n")
            gsub(/[\001-\010\013\014\016-\037\177]/, "")
            if ($0=="" && original ~ /\033/) next
            print
            fflush()
        }'
}

align_report_tables() {
    LC_ALL=C awk '
        BEGIN {for (i=0;i<256;i++) byte[sprintf("%c",i)]=i}
        function cell_width(value,    i,j,b,cp,bytes,width) {
            for (i=1;i<=length(value);i+=bytes) {
                b=byte[substr(value,i,1)]
                bytes=1; cp=b
                if (b>=194 && b<=223) {bytes=2; cp=b-192}
                else if (b>=224 && b<=239) {bytes=3; cp=b-224}
                else if (b>=240 && b<=244) {bytes=4; cp=b-240}
                for(j=1;j<bytes;j++) cp=cp*64+byte[substr(value,i+j,1)]-128
                if ((cp>=768 && cp<=879) || (cp>=65024 && cp<=65039) || cp==8205) continue
                # Hangul, CJK and fullwidth forms occupy two terminal columns.
                if ((cp>=4352 && cp<=4447) || cp==9001 || cp==9002 ||
                    (cp>=11904 && cp<=42191 && cp!=12351) || (cp>=44032 && cp<=55203) ||
                    (cp>=63744 && cp<=64255) || (cp>=65040 && cp<=65049) ||
                    (cp>=65072 && cp<=65135) || (cp>=65281 && cp<=65376) ||
                    (cp>=65504 && cp<=65510) || (cp>=127744 && cp<=129791) ||
                    (cp>=131072 && cp<=262141)) width+=2
                else width++
            }
            return width
        }
        function flush(    row,col) {
            if (rows==1) print first
            if (rows>1) {
                for (row=1;row<=rows;row++) {
                    for (col=1;col<columns;col++)
                        printf "%s%*s | ", text[row,col], widest[col]-width[row,col], ""
                    print text[row,columns]
                }
            }
            delete text; delete width; delete widest
            rows=columns=0
        }
        {
            count=split($0, fields, /[[:blank:]]+\|[[:blank:]]+/)
            # Preserve bordered tables such as the original nvidia-smi output.
            if (count<2 || /^[[:blank:]]*[|+]/) {flush(); print; next}
            if (columns!=count) flush()
            if (!rows) first=$0
            columns=count; rows++
            for (col=1;col<=columns;col++) {
                sub(/^[[:blank:]]+/, "", fields[col])
                sub(/[[:blank:]]+$/, "", fields[col])
                text[rows,col]=fields[col]
                width[rows,col]=cell_width(fields[col])
                if (width[rows,col]>widest[col]) widest[col]=width[rows,col]
            }
        }
        END {flush()}'
}
