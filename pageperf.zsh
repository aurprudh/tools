# ============================================================================
# pageperf
#
# Measures download size, connection time, TTFB and total response time
# for one or more URLs.
#
# Options:
#
#   --cachebreak
#   --export FILE
#   --file FILE
#   --limit N
#   --log
#   --repeat N
#   --report
#   --resume
#   --sitemap URL
#   --slowest N
#   --user USER[:PASSWORD]
#   --version
#
# Examples:
#
#   pageperf "https://example.com"
#
#   pageperf --file urls.txt --repeat 10 --cachebreak --export before.json
#   pageperf --file urls.txt --repeat 10 --cachebreak --export after.json
#   Open pageperf-compare.html locally and select both JSON files.
#
#   pageperf --sitemap "https://example.com/sitemap.xml" --limit 100 --report
#
# --sitemap supports simple UTF-8 XML sitemaps and sitemap indexes, but not
# gzip files or XML features such as CDATA, DTDs or numeric character references.
# It cannot be combined with --file, positional URLs, or --resume.
#
#   pageperf \
#     --file urls.txt \
#     --limit 100 \
#     --repeat 5 \
#     --cachebreak \
#     --report \
#     --slowest 10 \
#     --log
#
# Resume an interrupted scan by reusing the same measurement options:
#
#   pageperf \
#     --file urls.txt \
#     --limit 100 \
#     --repeat 5 \
#     --cachebreak \
#     --report \
#     --slowest 10 \
#     --log \
#     --resume
# ============================================================================


# ----------------------------------------------------------------------------
# Public function
#
# Handles optional logging through tee. The scan itself runs in
# _pageperf_run so the redirection remains scoped to pageperf.
# ----------------------------------------------------------------------------

pageperf() {
  local version="1.1.0"
  local arg

  for arg in "$@"; do
    if [[ "$arg" == "--version" ]]; then
      printf 'pageperf %s\n' "$version"
      return 0
    fi
  done

  zmodload zsh/zutil 2>/dev/null || {
    echo "Error: unable to load zsh/zutil."
    return 1
  }

  local -a original_arguments
  local -a log_option
  local -a file_option

  local filename=""
  local log_file=""
  local timestamp=""
  local pageperf_status=0

  original_arguments=("$@")

  # Parse only the options required to determine the log filename.
  zparseopts -D -E -- \
    -log=log_option \
    -file:=file_option

  if (( ${#file_option} )); then
    filename="${file_option[2]}"
  fi

  # Logging is disabled.
  if (( ! ${#log_option} )); then
    _pageperf_run "${original_arguments[@]}"
    return $?
  fi

  timestamp="$(date '+%Y%m%d-%H%M%S')"

  # Reuse the input filename and directory when available.
  if [[ -n "$filename" ]]; then
    if [[ "$filename" == *.* ]]; then
      log_file="${filename%.*}-${timestamp}.log"
    else
      log_file="${filename}-${timestamp}.log"
    fi
  else
    log_file="pageperf-${timestamp}.log"
  fi

  local log_directory="${log_file:h}"

  if [[ "$log_directory" != "." && ! -d "$log_directory" ]]; then
    mkdir -p "$log_directory" || {
      echo "Error: unable to create log directory: $log_directory"
      return 1
    }
  fi

  # Duplicate stdout and stderr to console and log file.
  _pageperf_run "${original_arguments[@]}" 2>&1 | tee "$log_file"

  local -a pipeline_status
  pipeline_status=("${pipestatus[@]}")
  pageperf_status="${pipeline_status[1]}"

  echo ""
  echo "Log file created: $log_file"

  return "$pageperf_status"
}


# ----------------------------------------------------------------------------
# Load page locations from a sitemap or sitemap index.
# ----------------------------------------------------------------------------

_pageperf_parse_sitemap() {
  setopt localoptions extendedglob

  local xml="$1"
  local text tag name kind="" root="" item="" location="" decoded entity
  local -a stack locations
  local closed_root=0 self_closing=0

  xml="${xml#$'\xef\xbb\xbf'}"

  if [[ "$xml" == $'\x1f\x8b'* ]]; then
    echo "Error: compressed sitemaps are not supported." >&2
    return 1
  fi

  while [[ -n "$xml" ]]; do
    if [[ "$xml" != *'<'* ]]; then
      [[ "$xml" == [[:space:]]# ]] && break
      echo "Error: invalid sitemap XML (unexpected text)." >&2
      return 1
    fi

    text="${xml%%<*}"
    xml="${xml#*<}"
    if (( ${#stack} == 3 )) && [[ "${stack[3]}" == "${root%${root##*:}}loc" && "${stack[2]}" == "$item" ]]; then
      location+="$text"
    elif (( ${#stack} == 0 )) && [[ "$text" != [[:space:]]# ]]; then
      echo "Error: invalid sitemap XML (unexpected text)." >&2
      return 1
    fi

    if [[ "$xml" == '!--'* ]]; then
      if [[ "$xml" != *'-->'* ]]; then
        echo "Error: invalid sitemap XML (unclosed comment)." >&2
        return 1
      fi
      xml="${xml#*-->}"
      continue
    fi
    if [[ "$xml" != *'>'* ]]; then
      echo "Error: invalid sitemap XML (unclosed tag)." >&2
      return 1
    fi
    tag="${xml%%>*}"
    xml="${xml#*>}"

    if [[ "$tag" == \?xml\ *\? || "$tag" == \?xml\? ]]; then
      if (( ${#stack} || closed_root )) || [[ -n "$kind" ]]; then
        echo "Error: invalid sitemap XML declaration." >&2
        return 1
      fi
      if [[ "${(L)tag}" == *encoding* ]] &&
         [[ ! "${(L)tag}" =~ 'encoding[[:space:]]*=[[:space:]]*["\x27](utf-8|us-ascii)["\x27]' ]]; then
        echo "Error: only UTF-8 sitemap XML is supported." >&2
        return 1
      fi
      continue
    fi
    if [[ "$tag" == '!'* || "$tag" == \?* ]]; then
      echo "Error: unsupported sitemap XML declaration or markup." >&2
      return 1
    fi

    if [[ "$tag" == /* ]]; then
      name="${tag#/}"
      name="${name%%[[:space:]]#}"
      if (( ! ${#stack} )) || [[ "$name" != "${stack[-1]}" ]]; then
        echo "Error: invalid sitemap XML (mismatched closing tag)." >&2
        return 1
      fi
      if (( ${#stack} == 3 )) && [[ "$name" == "${root%${root##*:}}loc" ]] &&
         [[ "${stack[2]}" == "$item" ]]; then
        location="${location##[[:space:]]#}"
        location="${location%%[[:space:]]#}"
        decoded=""
        while [[ "$location" == *'&'* ]]; do
          decoded+="${location%%&*}"
          location="${location#*&}"
          if [[ "$location" != *';'* ]]; then
            echo "Error: invalid sitemap XML entity." >&2
            return 1
          fi
          entity="${location%%;*}"
          location="${location#*;}"
          case "$entity" in
            amp) decoded+='&' ;;
            lt) decoded+='<' ;;
            gt) decoded+='>' ;;
            quot) decoded+='"' ;;
            apos) decoded+="'" ;;
            *) echo "Error: unsupported sitemap XML entity: &$entity;" >&2; return 1 ;;
          esac
        done
        decoded+="$location"
        if [[ "$decoded" == *$'\n'* || "$decoded" == *$'\r'* ]]; then
          echo "Error: a sitemap location contains a line break." >&2
          return 1
        fi
        [[ -n "$decoded" ]] && locations+=("$decoded")
        location=""
      fi
      stack[-1]=()
      (( ${#stack} == 0 )) && closed_root=1
      continue
    fi

    self_closing=0
    if [[ "$tag" == */ ]]; then
      self_closing=1
      tag="${tag%/}"
    fi
    name="${tag%%[[:space:]]*}"
    if [[ -z "$name" || "$name" == *[!a-zA-Z0-9_:.-]* ]]; then
      echo "Error: invalid sitemap XML tag." >&2
      return 1
    fi
    if (( ${#stack} == 0 )); then
      if (( closed_root )) || [[ "${name##*:}" != urlset && "${name##*:}" != sitemapindex ]]; then
        echo "Error: expected a single urlset or sitemapindex." >&2
        return 1
      fi
      root="$name"
      kind="${name##*:}"
      if [[ "$kind" == urlset ]]; then
        item="${root%${root##*:}}url"
      else
        item="${root%${root##*:}}sitemap"
      fi
    elif (( ${#stack} >= 3 )) && [[ "${stack[3]}" == "${root%${root##*:}}loc" && "${stack[2]}" == "$item" ]]; then
      echo "Error: nested markup in a sitemap location is not supported." >&2
      return 1
    fi
    if (( ! self_closing )); then
      stack+=("$name")
    elif (( ${#stack} == 0 )); then
      closed_root=1
    fi
  done

  if [[ -z "$kind" ]] || (( ${#stack} || ! closed_root )); then
    echo "Error: invalid sitemap XML (unclosed root)." >&2
    return 1
  fi
  print -r -- "$kind"
  if (( ${#locations} )); then
    print -rl -- "${locations[@]}"
  fi
}

_pageperf_sitemap_urls() {
  local sitemap_url="$1"
  local limit_count="$2"
  shift 2
  local -a curl_options
  curl_options=("$@")
  local -a pending_sitemaps entries
  local -A seen_sitemaps seen_pages
  local current_sitemap parsed kind url xml
  local page_count=0

  pending_sitemaps=("$sitemap_url")
  while (( ${#pending_sitemaps} )); do
    current_sitemap="${pending_sitemaps[1]}"
    pending_sitemaps[1]=()
    [[ -n "${seen_sitemaps[$current_sitemap]}" ]] && continue
    seen_sitemaps[$current_sitemap]=1

    xml="$(curl --silent --show-error --fail --location --compressed \
      "${curl_options[@]}" -- "$current_sitemap")" || {
      echo "Error: unable to load sitemap: $current_sitemap" >&2
      return 1
    }
    parsed="$(_pageperf_parse_sitemap "$xml")" || {
      echo "Error: unable to parse sitemap: $current_sitemap" >&2
      return 1
    }

    entries=("${(@f)parsed}")
    kind="${entries[1]}"
    entries[1]=()
    for url in "${entries[@]}"; do
      [[ "$url" != http://* && "$url" != https://* ]] && continue
      if [[ "$kind" == "sitemapindex" ]]; then
        [[ -z "${seen_sitemaps[$url]}" ]] && pending_sitemaps+=("$url")
      elif [[ -z "${seen_pages[$url]}" ]]; then
        seen_pages[$url]=1
        print -r -- "$url"
        (( page_count++ ))
        if (( limit_count > 0 && page_count >= limit_count )); then
          return 0
        fi
      fi
    done
  done
}


# ----------------------------------------------------------------------------
# Export completed URL averages without depending on an external JSON tool.
# Write atomically so an interrupted export cannot destroy a previous report.
# ----------------------------------------------------------------------------

_pageperf_export() {
  local destination="$1" results="$2" started="$3" ended="$4"
  local repeats="$5" cachebreak="$6" selected="$7" completed="$8" resumed="$9"
  local temporary

  temporary="$(mktemp "${destination}.tmp.XXXXXX")" || {
    echo "Error: unable to create JSON export: $destination" >&2
    return 1
  }

  if LC_ALL=C awk -F '\t' \
    -v started="$started" -v ended="$ended" -v repeats="$repeats" \
    -v cachebreak="$cachebreak" -v selected="$selected" \
    -v completed="$completed" -v resumed="$resumed" '
    function quote(value,    result, i, character) {
      result = "\""
      for (i = 1; i <= length(value); i++) {
        character = substr(value, i, 1)
        if (character == "\\") result = result "\\\\"
        else if (character == "\"") result = result "\\\""
        else if (character in controls) result = result controls[character]
        else result = result character
      }
      return result "\""
    }
    BEGIN {
      for (i = 1; i < 32; i++) controls[sprintf("%c", i)] = sprintf("\\u%04x", i)
      printf "{\n  \"schemaVersion\": 1,\n"
      printf "  \"startedAt\": %s,\n  \"endedAt\": %s,\n", quote(started), quote(ended)
      printf "  \"resumed\": %s,\n", (resumed ? "true" : "false")
      printf "  \"options\": {\"repeat\": %d, \"cachebreak\": %s},\n", repeats, (cachebreak ? "true" : "false")
      printf "  \"selectedUrls\": %d,\n  \"completedUrls\": %d,\n", selected, completed
      printf "  \"complete\": %s,\n  \"pages\": [", (completed == selected ? "true" : "false")
    }
    NF {
      printf "%s\n    {\"url\": %s, \"sizeBytes\": %s, \"connectSeconds\": %s, \"ttfbSeconds\": %s, \"totalSeconds\": %s, \"runs\": %d, \"httpStatus\": %s}",
        (count++ ? "," : ""), quote($1), $2, $3, $4, $5, $6, (NF >= 7 ? $7 + 0 : "null")
    }
    END { printf "\n  ]\n}\n" }
  ' "$results" > "$temporary" && mv -f -- "$temporary" "$destination"; then
    echo "JSON export created: $destination"
  else
    rm -f -- "$temporary"
    echo "Error: unable to write JSON export: $destination. Checkpoint files retained." >&2
    return 1
  fi

  return 0
}


# ----------------------------------------------------------------------------
# Internal scan function
# ----------------------------------------------------------------------------

_pageperf_run() {
  # Keep traps local to this function.
  setopt localtraps

  # Force decimal values to use a dot, independently of the macOS locale.
  local LC_NUMERIC=C

  zmodload zsh/zutil 2>/dev/null || {
    echo "Error: unable to load zsh/zutil."
    return 1
  }

  # Option arrays are reset for every execution.
  local -a cachebreak
  local -a report
  local -a resume
  local -a log_option
  local -a user_option
  local -a file_option
  local -a sitemap_option
  local -a limit_option
  local -a repeat_option
  local -a slowest_option
  local -a export_option

  zparseopts -D -E -- \
    -cachebreak=cachebreak \
    -report=report \
    -resume=resume \
    -log=log_option \
    -user:=user_option \
    -file:=file_option \
    -sitemap:=sitemap_option \
    -limit:=limit_option \
    -repeat:=repeat_option \
    -slowest:=slowest_option \
    -export:=export_option || return 1

  local filename=""
  local sitemap_url=""
  local credentials=""
  local limit_count=0
  local repeat_count=1
  local slowest_count=0
  local export_file=""

  local -a urls
  local -a curl_options

  # --------------------------------------------------------------------------
  # Read option values
  # --------------------------------------------------------------------------

  if (( ${#user_option} )); then
    credentials="${user_option[2]}"
  fi

  if (( ${#file_option} )); then
    filename="${file_option[2]}"
  fi

  if (( ${#sitemap_option} )); then
    sitemap_url="${sitemap_option[2]}"
  fi

  if (( ${#limit_option} )); then
    limit_count="${limit_option[2]}"
  fi

  if (( ${#repeat_option} )); then
    repeat_count="${repeat_option[2]}"
  fi

  if (( ${#slowest_option} )); then
    slowest_count="${slowest_option[2]}"
  fi

  if (( ${#export_option} )); then
    export_file="${export_option[2]}"
    if [[ -z "$export_file" || -d "$export_file" ]]; then
      echo "Error: --export requires an output file."
      return 1
    fi
  fi

  # --------------------------------------------------------------------------
  # Validate options
  # --------------------------------------------------------------------------

  if [[ ! "$limit_count" =~ '^[0-9]+$' ]]; then
    echo "Error: --limit must be a positive integer or 0."
    return 1
  fi

  if [[ ! "$repeat_count" =~ '^[1-9][0-9]*$' ]]; then
    echo "Error: --repeat must be a positive integer."
    return 1
  fi

  if [[ ! "$slowest_count" =~ '^[0-9]+$' ]]; then
    echo "Error: --slowest must be a positive integer or 0."
    return 1
  fi

  if (( ${#resume} )) && [[ -z "$filename" ]]; then
    echo "Error: --resume requires --file."
    return 1
  fi

  if (( ${#sitemap_option} )); then
    if [[ "$sitemap_url" != http://* && "$sitemap_url" != https://* ]]; then
      echo "Error: --sitemap requires an HTTP or HTTPS URL."
      return 1
    fi
    if (( ${#file_option} || $# )); then
      echo "Error: --sitemap cannot be combined with --file or positional URLs."
      return 1
    fi
  fi

  # --------------------------------------------------------------------------
  # Curl authentication
  # --------------------------------------------------------------------------

  if [[ -n "$credentials" ]]; then
    curl_options+=(--user "$credentials")
  fi

  # --------------------------------------------------------------------------
  # Load URLs
  #
  # Rules:
  #   - only lines beginning with http:// or https:// are loaded;
  #   - empty lines, comments and other content are ignored;
  #   - duplicate URLs are ignored;
  #   - --limit applies to valid and unique URLs, not physical lines.
  # --------------------------------------------------------------------------

  local url
  local -A seen_urls

  if [[ -n "$sitemap_url" ]]; then
    local sitemap_locations
    sitemap_locations="$(_pageperf_sitemap_urls "$sitemap_url" "$limit_count" "${curl_options[@]}")" || return 1
    if [[ -n "$sitemap_locations" ]]; then
      urls=("${(@f)sitemap_locations}")
    fi
  elif [[ -n "$filename" ]]; then
    if [[ ! -f "$filename" ]]; then
      echo "Error: file not found: $filename"
      return 1
    fi

    while IFS= read -r url || [[ -n "$url" ]]; do
      # Remove carriage return from Windows CRLF files.
      url="${url%$'\r'}"

      # Keep only HTTP/HTTPS URLs.
      [[ "$url" != http://* && "$url" != https://* ]] && continue

      # Ignore duplicates.
      if [[ -z "${seen_urls[$url]}" ]]; then
        urls+=("$url")
        seen_urls[$url]=1
      fi

      # Stop after loading the requested number of valid URLs.
      if (( limit_count > 0 && ${#urls} >= limit_count )); then
        break
      fi
    done < "$filename"
  else
    for url in "$@"; do
      [[ "$url" != http://* && "$url" != https://* ]] && continue

      if [[ -z "${seen_urls[$url]}" ]]; then
        urls+=("$url")
        seen_urls[$url]=1
      fi

      if (( limit_count > 0 && ${#urls} >= limit_count )); then
        break
      fi
    done
  fi

  # --------------------------------------------------------------------------
  # Check loaded URLs
  # --------------------------------------------------------------------------

  if (( ${#urls} == 0 )); then
    echo "No valid URL found."
    echo ""
    echo "Usage:"
    echo "  pageperf [options] <url>"
    echo "  pageperf [options] --file <file>"
    echo "  pageperf [options] --sitemap <url>"
    echo ""
    echo "Options:"
    echo "  --cachebreak        Add a unique cache-break parameter"
    echo "  --export FILE       Save scan averages and options as JSON for pageperf-compare.html"
    echo "  --file FILE         Read URLs from a file"
    echo "  --limit N           Scan only the first N valid URLs"
    echo "                      Use 0 or omit the option for no limit"
    echo "  --log               Create a timestamped log file"
    echo "  --repeat N          Run each URL N times"
    echo "  --report            Display the final report"
    echo "  --resume            Resume an interrupted file scan"
    echo "  --sitemap URL       Read URLs from a simple, uncompressed UTF-8 XML sitemap"
    echo "                      Sitemap indexes are supported; CDATA, DTDs and numeric entities are not"
    echo "                      Cannot be combined with --file, URLs, or --resume"
    echo "  --slowest N         Display the N slowest pages"
    echo "  --user VALUE        Set curl credentials"
    echo "  --version           Show the pageperf version"
    echo ""
    echo "Examples:"
    echo '  pageperf "https://example.com"'
    echo "  pageperf --file urls.txt --limit 10 --report"
    echo "  pageperf --file urls.txt --repeat 5 --report --log"
    echo "  pageperf --file urls.txt --limit 100 --resume"
    echo "  pageperf --sitemap https://example.com/sitemap.xml --limit 10 --report"
    return 1
  fi

  # --------------------------------------------------------------------------
  # Persistent checkpoint files
  #
  # state file:
  #   one completed URL per line
  #
  # config file:
  #   fingerprint of the selected URLs and measurement options
  #
  # results file columns:
  #   URL
  #   average size
  #   average connection time
  #   average TTFB
  #   average total time
  #   successful runs
  #   last HTTP status (absent in checkpoints created before version 1.1)
  # --------------------------------------------------------------------------

  local checkpoint_base
  local state_file
  local config_file
  local results_file

  if [[ -n "$filename" ]]; then
    if [[ "$filename" == *.* ]]; then
      checkpoint_base="${filename%.*}"
    else
      checkpoint_base="$filename"
    fi
  else
    checkpoint_base="pageperf"
  fi

  state_file="${checkpoint_base}.pageperf.state"
  config_file="${checkpoint_base}.pageperf.config"
  results_file="${checkpoint_base}.pageperf.results"

  if [[ -n "$export_file" ]]; then
    local protected_file
    for protected_file in "$filename" "$state_file" "$config_file" "$results_file"; do
      if [[ -n "$protected_file" && "${export_file:A}" == "${protected_file:A}" ]]; then
        echo "Error: --export must not overwrite the input or checkpoint files."
        return 1
      fi
    done
  fi

  # --------------------------------------------------------------------------
  # Initialize or resume checkpoint
  # --------------------------------------------------------------------------

  local checkpoint_fingerprint
  local stored_fingerprint
  local cachebreak_enabled=0
  local already_scanned=0

  (( ${#cachebreak} )) && cachebreak_enabled=1

  if ! command -v shasum >/dev/null 2>&1; then
    echo "Error: shasum is required to validate scan checkpoints."
    return 1
  fi

  checkpoint_fingerprint="$(
    printf '%s\0' \
      "pageperf-checkpoint-v1" \
      "$limit_count" \
      "$repeat_count" \
      "$cachebreak_enabled" \
      "$credentials" \
      "${urls[@]}" \
    | shasum -a 256
  )" || {
    echo "Error: unable to create checkpoint fingerprint."
    return 1
  }
  checkpoint_fingerprint="${checkpoint_fingerprint%% *}"

  if [[ ! "$checkpoint_fingerprint" =~ '^[0-9a-f]{64}$' ]]; then
    echo "Error: unable to create checkpoint fingerprint."
    return 1
  fi

  if (( ${#resume} )); then
    if [[ ! -f "$state_file" || ! -f "$config_file" || ! -f "$results_file" ]]; then
      echo "Error: no resumable scan found."
      echo ""
      echo "Expected files:"
      echo "  $state_file"
      echo "  $config_file"
      echo "  $results_file"
      return 1
    fi

    IFS= read -r stored_fingerprint < "$config_file"
    if [[ "$stored_fingerprint" != "$checkpoint_fingerprint" ]]; then
      echo "Error: checkpoint does not match the selected URLs or measurement options."
      echo "Start a new scan without --resume to replace the checkpoint."
      return 1
    fi

    already_scanned=$(
      LC_ALL=C awk 'NF { count++ } END { print count + 0 }' "$state_file"
    )
  else
    # A new scan resets previous checkpoint data.
    : > "$state_file"
    : > "$results_file"
    if ! (
      umask 077
      printf '%s\n' "$checkpoint_fingerprint" > "$config_file"
    ); then
      echo "Error: unable to write checkpoint configuration: $config_file"
      return 1
    fi
    chmod 600 "$config_file" || {
      echo "Error: unable to protect checkpoint configuration: $config_file"
      return 1
    }
  fi

  # --------------------------------------------------------------------------
  # Scan information
  # --------------------------------------------------------------------------

  local total_urls=${#urls}
  local remaining_urls=$(( total_urls - already_scanned ))
  local padding=${#total_urls}

  # Protect against a checkpoint containing more URLs than the current limit.
  if (( remaining_urls < 0 )); then
    remaining_urls=0
  fi

  local scan_start_timestamp
  local scan_end_timestamp

  scan_start_timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

  echo ""
  echo "============================================================"
  echo "PAGEPERF SCAN"
  echo "============================================================"
  echo "Started at:      $scan_start_timestamp"
  echo "URLs selected:   $total_urls"
  echo "Already scanned: $already_scanned"
  echo "Remaining:       $remaining_urls"
  echo "Repeat count:    $repeat_count"

  if (( limit_count > 0 )); then
    echo "URL limit:       $limit_count"
  else
    echo "URL limit:       none"
  fi

  if (( ${#resume} )); then
    echo "Resume:          enabled"
  else
    echo "Resume:          disabled"
  fi

  if (( ${#cachebreak} )); then
    echo "Cache break:     enabled"
  else
    echo "Cache break:     disabled"
  fi

  if [[ -n "$filename" ]]; then
    echo "Input file:      $filename"
  elif [[ -n "$sitemap_url" ]]; then
    echo "Sitemap:         $sitemap_url"
  fi

  echo "State file:      $state_file"
  echo "Results file:    $results_file"
  echo "============================================================"

  # --------------------------------------------------------------------------
  # Scan variables
  # --------------------------------------------------------------------------

  local url_index=0
  local failed_urls=0
  local failed_runs=0

  local request_url
  local separator
  local cachebreak_value
  local metrics

  local size
  local connect_time
  local ttfb
  local total_time
  local http_code
  local curl_status

  local run_number
  local successful_runs
  local url_run_failed

  local -F sum_size
  local -F sum_connect
  local -F sum_ttfb
  local -F sum_total

  local -F avg_size
  local -F avg_size_mb
  local -F avg_connect
  local -F avg_ttfb
  local -F avg_total

  local indicator
  local last_http_code

  # --------------------------------------------------------------------------
  # Process URLs
  # --------------------------------------------------------------------------

  for url in "${urls[@]}"; do
    (( url_index++ ))

    # Skip URLs completed during a previous run.
    if (( ${#resume} )) && grep -Fqx -- "$url" "$state_file"; then
      continue
    fi

    echo ""
    printf "URL [%0*d/%d] : %s\n" \
      "$padding" \
      "$url_index" \
      "$total_urls" \
      "$url"

    successful_runs=0
    url_run_failed=0
    last_http_code=""

    sum_size=0.0
    sum_connect=0.0
    sum_ttfb=0.0
    sum_total=0.0

    for (( run_number = 1; run_number <= repeat_count; run_number++ )); do
      request_url="$url"

      # ----------------------------------------------------------------------
      # Cache break
      # ----------------------------------------------------------------------

      if (( ${#cachebreak} )); then
        separator="?"

        if [[ "$request_url" == *\?* ]]; then
          separator="&"
        fi

        # macOS date does not reliably support nanoseconds with %N.
        cachebreak_value="$(
          date +%s
        )-$$-${RANDOM}-${url_index}-${run_number}"

        request_url="${request_url}${separator}cachebreak=${cachebreak_value}"
      fi

      # ----------------------------------------------------------------------
      # Execute curl
      # ----------------------------------------------------------------------

      metrics=$(
        LC_ALL=C curl \
          --silent \
          --show-error \
          --location \
          "${curl_options[@]}" \
          --output /dev/null \
          --write-out $'%{size_download}\t%{time_connect}\t%{time_starttransfer}\t%{time_total}\t%{http_code}' \
          "$request_url"
      )

      curl_status=$?

      if (( curl_status != 0 )); then
        printf "  ✗ Run %d/%d failed (curl exit code: %d)\n" \
          "$run_number" \
          "$repeat_count" \
          "$curl_status"

        (( failed_runs++ ))
        url_run_failed=1
        continue
      fi

      IFS=$'\t' read -r \
        size \
        connect_time \
        ttfb \
        total_time \
        http_code <<< "$metrics"

      if [[ -z "$size" ||
            -z "$connect_time" ||
            -z "$ttfb" ||
            -z "$total_time" ||
            -z "$http_code" ]]; then

        printf "  ✗ Run %d/%d returned invalid metrics\n" \
          "$run_number" \
          "$repeat_count"

        (( failed_runs++ ))
        url_run_failed=1
        continue
      fi

      (( sum_size += size ))
      (( sum_connect += connect_time ))
      (( sum_ttfb += ttfb ))
      (( sum_total += total_time ))

      (( successful_runs++ ))
      last_http_code="$http_code"

      if (( repeat_count > 1 )); then
        printf "  Run %d/%d: HTTP %s | TTFB %.3f s | Total %.3f s\n" \
          "$run_number" \
          "$repeat_count" \
          "$http_code" \
          "$ttfb" \
          "$total_time"
      fi
    done

    # ------------------------------------------------------------------------
    # Incomplete URL
    #
    # An URL is checkpointed only when all requested runs succeeded.
    # Otherwise, it will be retried entirely with --resume.
    # ------------------------------------------------------------------------

    if (( successful_runs != repeat_count || url_run_failed != 0 )); then
      echo "  ✗ URL incomplete"
      echo "  It will be retried completely with --resume."

      (( failed_urls++ ))
      continue
    fi

    # ------------------------------------------------------------------------
    # Calculate averages
    # ------------------------------------------------------------------------

    (( avg_size = sum_size / successful_runs ))
    (( avg_size_mb = avg_size / 1000000.0 ))
    (( avg_connect = sum_connect / successful_runs ))
    (( avg_ttfb = sum_ttfb / successful_runs ))
    (( avg_total = sum_total / successful_runs ))

    # ------------------------------------------------------------------------
    # TTFB indicator
    # ------------------------------------------------------------------------

    if (( avg_ttfb < 0.5 )); then
      indicator="✓"
    elif (( avg_ttfb < 1.5 )); then
      indicator="⚠"
    else
      indicator="✗"
    fi

    # ------------------------------------------------------------------------
    # Display URL result
    # ------------------------------------------------------------------------

    printf "  %s HTTP status: %s\n" \
      "$indicator" \
      "$last_http_code"

    printf "  Average download size: %.2f MB\n" \
      "$avg_size_mb"

    printf "  Average connect time: %.3f s\n" \
      "$avg_connect"

    printf "  Average TTFB: %.3f s\n" \
      "$avg_ttfb"

    printf "  Average total time: %.3f s\n" \
      "$avg_total"

    # ------------------------------------------------------------------------
    # Save result, then mark the URL as completed.
    # ------------------------------------------------------------------------

    LC_ALL=C printf "%s\t%.6f\t%.6f\t%.6f\t%.6f\t%d\t%s\n" \
      "$url" \
      "$avg_size" \
      "$avg_connect" \
      "$avg_ttfb" \
      "$avg_total" \
      "$successful_runs" \
      "$last_http_code" >> "$results_file"

    printf "%s\n" "$url" >> "$state_file"
  done

  # --------------------------------------------------------------------------
  # Export before checkpoint cleanup, including partial scans.
  # --------------------------------------------------------------------------

  local completed_selected_count=0
  for url in "${urls[@]}"; do
    if grep -Fqx -- "$url" "$state_file"; then
      (( completed_selected_count++ ))
    fi
  done
  scan_end_timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

  if [[ -n "$export_file" ]]; then
    _pageperf_export "$export_file" "$results_file" \
      "$scan_start_timestamp" "$scan_end_timestamp" "$repeat_count" \
      "$cachebreak_enabled" "$total_urls" "$completed_selected_count" \
      "${#resume}" || return 1
  fi

  if [[ ! -s "$results_file" ]]; then
    echo ""
    echo "No successful request."
    echo ""
    echo "Checkpoint files retained:"
    echo "  $state_file"
    echo "  $config_file"
    echo "  $results_file"
    return 1
  fi

  # ==========================================================================
  # FINAL REPORT
  # ==========================================================================

  if (( ${#report} )); then
    echo ""
    echo "============================================================"
    echo "REPORT"
    echo "============================================================"

    LC_ALL=C awk -F '\t' \
      -v failed_runs="$failed_runs" \
      -v failed_urls="$failed_urls" '
      {
        pages++
        runs += $6

        total_size += $2
        total_ttfb += $4
        total_time += $5

        if (pages == 1 || $4 < min_ttfb) {
          min_ttfb = $4
          min_ttfb_url = $1
        }

        if (pages == 1 || $4 > max_ttfb) {
          max_ttfb = $4
          max_ttfb_url = $1
        }

        if (pages == 1 || $5 < min_total) {
          min_total = $5
          min_total_url = $1
        }

        if (pages == 1 || $5 > max_total) {
          max_total = $5
          max_total_url = $1
        }

        if (pages == 1 || $2 > max_size) {
          max_size = $2
          max_size_url = $1
        }
      }

      END {
        printf "Pages completed:       %d\n", pages
        printf "Successful requests:   %d\n", runs
        printf "Failed URLs this run:  %d\n", failed_urls
        printf "Failed requests:       %d\n", failed_runs
        printf "Average page size:     %.2f MB\n",
          (total_size / pages) / 1000000

        printf "\n"

        printf "Average TTFB:          %.3f s\n",
          total_ttfb / pages
        printf "Minimum TTFB:          %.3f s\n",
          min_ttfb
        printf "Maximum TTFB:          %.3f s\n",
          max_ttfb

        printf "\n"

        printf "Average total time:    %.3f s\n",
          total_time / pages
        printf "Minimum total time:    %.3f s\n",
          min_total
        printf "Maximum total time:    %.3f s\n",
          max_total

        printf "\n"

        printf "Fastest page by TTFB:\n"
        printf "  %.3f s | %s\n",
          min_ttfb,
          min_ttfb_url

        printf "\n"

        printf "Slowest page by TTFB:\n"
        printf "  %.3f s | %s\n",
          max_ttfb,
          max_ttfb_url

        printf "\n"

        printf "Slowest page by total time:\n"
        printf "  %.3f s | %s\n",
          max_total,
          max_total_url

        printf "\n"

        printf "Largest page:\n"
        printf "  %.2f MB | %s\n",
          max_size / 1000000,
          max_size_url
      }
    ' "$results_file"

    echo "============================================================"
    echo ""
    echo "Indicators:"
    echo "  ✓ TTFB < 0.5 s"
    echo "  ⚠ TTFB between 0.5 s and 1.5 s"
    echo "  ✗ TTFB >= 1.5 s"
  fi

  # ==========================================================================
  # TOP SLOWEST PAGES
  # ==========================================================================

  if (( slowest_count > 0 )); then
    echo ""
    echo "============================================================"
    echo "TOP ${slowest_count} SLOWEST PAGES BY AVERAGE TTFB"
    echo "============================================================"

    LC_ALL=C sort \
      -t $'\t' \
      -k4,4nr \
      "$results_file" \
    | head -n "$slowest_count" \
    | LC_ALL=C awk -F '\t' '
        {
          if ($4 < 0.5) {
            indicator = "✓"
          } else if ($4 < 1.5) {
            indicator = "⚠"
          } else {
            indicator = "✗"
          }

          printf "%d. %s %.3f s | %.2f MB | %s\n",
            NR,
            indicator,
            $4,
            $2 / 1000000,
            $1
        }
      '

    echo "============================================================"
  fi

  # --------------------------------------------------------------------------
  # Determine whether the selected scan is complete
  # --------------------------------------------------------------------------

  echo ""
  echo "============================================================"
  echo "SCAN STATUS"
  echo "============================================================"
  echo "Completed at:    $scan_end_timestamp"
  echo "URLs completed:  $completed_selected_count/$total_urls"

  if (( completed_selected_count >= total_urls )); then
    echo "Status:          complete"
    echo "============================================================"

    rm -f "$state_file" "$config_file" "$results_file"

    echo ""
    echo "Checkpoint files removed."

    return 0
  fi

  echo "Status:          incomplete"
  echo "============================================================"
  echo ""
  if [[ -n "$filename" ]]; then
    echo "Resume the scan using the same options:"
    echo ""
    echo "  pageperf --file \"$filename\" --limit $limit_count --repeat $repeat_count --resume"
    echo ""
    echo "Also reuse --cachebreak, --user, --report, --slowest"
    echo "and --log when applicable."
  else
    echo "Resume is only available for scans started with --file."
  fi
  echo ""
  echo "Checkpoint files retained:"
  echo "  $state_file"
  echo "  $config_file"
  echo "  $results_file"

  return 2
}
