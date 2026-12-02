# See if it's time to do a full run or bail
shouldRun() {
    if [ "$FORCE" == "1" ]; then
        log "FORCE enabled: skipping last run time check."
        return
    fi

    if [ -e "$LASTFILE" ]; then

        NOW=$(date +%s)
        local LAST

        # Determine OS for stat command
        if [[ "$(uname -s)" == "Darwin" ]]; then
            # macOS (BSD stat)
            LAST=$(stat -f %m "$LASTFILE")
        else
            # Linux and others (GNU stat)
            LAST=$(stat -c %Y "$LASTFILE")
        fi

        # NB: arithmetic, not `expr` - `expr` exits 1 when the result is 0, which
        # kills the script under `set -e`.
        DIFF=$(( NOW - LAST ))
        HR_DIFF=$(( DIFF / 60 / 60 ))
        if [ "$HR_DIFF" -lt "$MIN_HOURS" ]; then
            log "Only $HR_DIFF hours have elapsed since the last backup. Waiting for at least $(( MIN_HOURS - HR_DIFF )) hours before running again."
            exit
        fi
    fi
}

# make sure we have a network connection, otherwise our purpose for this is futile
checkNetwork() {
    log "Checking network connectivity..."
    if ping -q -c 4 -W 5 google.com >/dev/null 2>&1; then
        NET_UP=true
        log "Network up."
    else
      log "The network is down, not running backup"
      exit -1
    fi  
}

# used by validateConfig - wipes out the bucket vars to make sure we're validating each one on its own
resetConfig() {
    FILTER_FILE=""
    SOURCE_PATH=""
    DESTINATION_PATH=""
    ARCHIVE_DESTINATION_PATH=""
}

# validate - as in make sure they are filled in - the bucket vars we're going to use.
validateConfig() {
    BADCFG=0
    for CFGFILE in "$SCRIPT_HOME"/config/*.sh;
    do 
        resetConfig
        source "$CFGFILE"

        echo "Validating required fields in: $CFGFILE"
        
        declare -a fields=("FILTER_FILE" "SOURCE_PATH" "DESTINATION_PATH" "ARCHIVE_DESTINATION_PATH")
        
        for field in "${fields[@]}"
        do
           TEST="$(echo -e "${!field}" | tr -d '[:space:]')"
           if [ -z "$TEST" ]; then
                echo -e "\tBAD: $field can not be empty!"
                BADCFG=1
           else
                echo -e "\tGood: $field (${!field})"
           fi
        done
    done

    if [ $BADCFG != 0 ]; then
        echo -e "\nThere are errors in you config files. Please correct them.\n"
        exit
    fi

}

# run the indiivual backup for each bucket config
runBackups() {
    for CFGFILE in "$SCRIPT_HOME"/config/*.sh; 
    do 
        source "$CFGFILE"
        backup
    done
    finish
}

# This wraps up the rclone command and params to run each for each bucket config
backup() {
    log "Starting backup of $SOURCE_PATH dirs"
    NICE_CMD=""
    if [ $IS_ROOT == 1 ]; then
        NICE_CMD="nice -n $NICE"
    elif [ $USE_SUDO == 1 ]; then
        NICE_CMD="sudo nice -n $NICE"
    fi

    # The rclone call sits inside an `if` so that a non-zero exit reaches the
    # FAILURE branch instead of aborting the whole script via `set -e` (which
    # used to skip finish()/notifyFailure() entirely, i.e. failures were silent).
    #
    # --fast-list: list the destination in one pass (1,000 objects per request)
    # instead of one request per directory. On S3 a LIST is billed like a PUT, so
    # a tree of 150k one-file directories cost ~$0.75 per run without it.
    if (set -x; \
        /usr/bin/time -v -o "$LOGFILE" -a \
        $NICE_CMD rclone sync "$SOURCE_PATH" "$DESTINATION_PATH" \
            --config "$RCLONE_CONFIG_PATH" \
            --delete-excluded \
            --fast-list \
            --filter-from "$SCRIPT_HOME/config/$FILTER_FILE" \
            --log-file="$LOGFILE" \
            --log-level INFO \
            --track-renames \
            --skip-links \
            --stats-log-level DEBUG \
            --update >> "$LOGFILE"
    ); then
        log "FINISHED BACKUP - ${SOURCE_PATH} dirs"
    else
        local RC=$?
        FAILURE=1
        log "BACKUP FAILED - ${SOURCE_PATH} dirs - rclone exit code ${RC}"
    fi

    #  --backup-dir=$ARCHIVE_DESTINATION_PATH \
    #  -vvv
    #  --dry-run  -vvv
}

# if configured, try to email you/someone if there's a problem with the backups
notifyFailure() {
    if [ -z "$(which curl)" ]; then
        log "curl not found, can't send notifications!"
    elif [ -n "${MAILGUN_APIKEY:-}" ] && [ "$MAILGUN_APIKEY" != "key-MYKEY" ]; then
        log "Attempting to notify about backup problem..."
        # Body goes via a temp file: a big log inlined as an argument exceeds the
        # kernel's per-argument limit (128 KiB) and curl never even starts.
        local BODY
        BODY=$(mktemp)
        {
            echo "Summary ($LOGFILE):"
            grep -E '\*\*SH\*\*|ERROR|Failed' "$LOGFILE" | tail -n 100
            echo; echo "--- last 60 log lines ---"
            tail -n 60 "$LOGFILE"
        } > "$BODY"
        RESULT=$(curl -o /dev/null -s -w "%{http_code}\n" --user "api:$MAILGUN_APIKEY" \
            https://api.mailgun.net/v3/"$MAILGUN_DOMAIN"/messages \
            -F from="$MAILGUN_FROM" \
            -F to="$MAILGUN_TO" \
            -F subject="$MAILGUN_SUBJECT" \
            -F "text=<$BODY" || true)
        rm -f "$BODY"

        if [[ $RESULT == 2* ]]; then
            log "Error email sent"
        else
            log "UNABLE to send error email! HTTP RESP: $RESULT"
        fi
    else
        log "Problem with backup, but no notification option configured..."
    fi
}

# Dead-man's switch: GET a monitor URL after every completed run so that a
# machine that stops running backups at all gets noticed. Works with anything
# that accepts a plain GET (uptime-kuma push monitors, healthchecks.io, ...).
# Both URLs are optional; set them in inc/local.sh.
pingMonitor() {
    local URL="${PUSH_URL_OK:-}"
    if [ "$FAILURE" == 1 ]; then
        URL="${PUSH_URL_FAIL:-}"
    fi
    if [ -z "$URL" ]; then
        return 0
    fi
    if [ -z "$(which curl)" ]; then
        log "curl not found, can't ping monitor!"
        return 0
    fi
    if curl -fsS -m 15 --retry 2 -o /dev/null "$URL"; then
        log "Monitor pinged: $(basename "${URL%%\?*}")"
    else
        log "UNABLE to reach monitor URL: $URL"
    fi
}


finish() {
    if [ $FAILURE == 1 ]; then
        # Don't touch LASTFILE: the next scheduled run retries instead of
        # waiting MIN_HOURS on top of a failure.
        log "Run had failures; leaving $(basename "$LASTFILE") alone so the next run retries."
        notifyFailure
    else
        touch "$LASTFILE"
    fi
    pingMonitor
}

# Anything unexpected that trips `set -e` (bad config, missing binary, ...)
# still gets reported rather than dying silently.
onUnexpectedExit() {
    local RC=$?
    if [ "$RC" != 0 ] && [ "$FAILURE" != 1 ]; then
        FAILURE=1
        log "UNEXPECTED EXIT (code $RC) at line ${BASH_LINENO[0]:-?} - backup did not complete"
        notifyFailure
        pingMonitor
    fi
}
