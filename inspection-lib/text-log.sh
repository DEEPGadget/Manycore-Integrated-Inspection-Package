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
