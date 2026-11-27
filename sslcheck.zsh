# sslcheck.zsh
# Inspect the SSL/TLS certificate exposed by a domain.
# Intended for zsh on macOS. Requires OpenSSL.

sslcheck() (
  emulate -L zsh
  local version="1.0.0"
  local domain=""
  local port=443
  local show_dates=0
  local show_domains=0
  local show_cert=0
  local show_issuer=0
  local show_subject=0
  local show_fingerprint=0
  local show_serial=0
  local show_chain=0
  local show_check=0
  local show_all=0
  local error_status=1
  local tmp_dir="" tmp_cert="" tmp_response="" tmp_errors="" tmp_chain_cert=""
  local not_before="" not_after="" start_epoch="" end_epoch="" now_epoch="" days_left=""
  local health_status="" hostname_status="" check_status=0
  local warning_days=30 critical_days=7
  local arg

  _sslcheck_usage() {
    cat <<'USAGE'
Usage:
  sslcheck <domain> [options]

Options:
  --port <port>  Connect to this port (default: 443)
  --dates        Show certificate validity dates and remaining days
  --domains      Show domains covered by the certificate (SAN)
  --cert         Show the leaf certificate in PEM format
  --issuer       Show the certificate issuer
  --subject      Show the certificate subject
  --fingerprint  Show the leaf certificate's SHA-256 fingerprint
  --serial       Show the leaf certificate's serial number
  --chain        Show the certificates sent by the server, in order
  --check        Check validity dates and hostname coverage
  --all          Show all information, including the chain, except PEM
  --version      Show the sslcheck version
  --help, -h     Show this help

Options can be combined. --check and --all check hostname coverage, but
do not verify the certificate's trust chain. Remaining days are truncated
to whole days; --check warns at 30 days and is critical at 7 days.
--all uses the same exit codes as --check.

Exit codes for --check:
  0  OK
  1  Warning
  2  Critical, expired, or not yet valid
  3  Connection, hostname mismatch, certificate parsing, or other error

Examples:
  sslcheck example.com
  sslcheck example.com --dates
  sslcheck example.com --domains
  sslcheck example.com --fingerprint
  sslcheck example.com --check
  sslcheck example.com --port 8443
  sslcheck example.com --all
  sslcheck example.com --cert
  sslcheck example.com --issuer --subject
USAGE
  }

  if (( $# == 0 )); then
    _sslcheck_usage
    return 1
  fi

  for arg in "$@"; do
    if [[ "$arg" == --check || "$arg" == --all ]]; then
      error_status=3
    fi
  done

  while (( $# > 0 )); do
    case "$1" in
      --dates)
        show_dates=1
        ;;
      --domains)
        show_domains=1
        ;;
      --cert)
        show_cert=1
        ;;
      --issuer)
        show_issuer=1
        ;;
      --subject)
        show_subject=1
        ;;
      --port)
        if (( $# < 2 )) || [[ "$2" != <-> ]]; then
          echo "Error: --port requires a numeric port from 1 to 65535." >&2
          return "$error_status"
        fi
        port="$2"
        shift
        ;;
      --fingerprint)
        show_fingerprint=1
        ;;
      --serial)
        show_serial=1
        ;;
      --chain)
        show_chain=1
        ;;
      --check)
        show_check=1
        ;;
      --all)
        show_all=1
        ;;
      --version)
        printf 'sslcheck %s\n' "$version"
        return 0
        ;;
      --help|-h)
        _sslcheck_usage
        return 0
        ;;
      --*)
        echo "Error: unknown option: $1" >&2
        echo "" >&2
        _sslcheck_usage >&2
        return "$error_status"
        ;;
      *)
        if [[ -n "$domain" ]]; then
          echo "Error: only one domain can be specified." >&2
          return "$error_status"
        fi
        domain="$1"
        ;;
    esac
    shift
  done

  if [[ -z "$domain" ]]; then
    echo "Error: domain is required." >&2
    echo "" >&2
    _sslcheck_usage >&2
    return "$error_status"
  fi

  if (( ${#port} > 5 )) || (( 10#$port < 1 || 10#$port > 65535 )); then
    echo "Error: --port requires a numeric port from 1 to 65535." >&2
    return "$error_status"
  fi

  if ! command -v openssl >/dev/null 2>&1; then
    echo "Error: openssl was not found." >&2
    return "$error_status"
  fi

  trap 'if [[ -n "$tmp_dir" ]]; then rm -f -- "$tmp_dir/leaf.pem" "$tmp_dir/response" "$tmp_dir/errors" "$tmp_dir/chain.pem"; rmdir -- "$tmp_dir"; fi' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  tmp_dir="$(mktemp -d -t sslcheck.XXXXXX)" || {
    echo "Error: unable to create temporary directory." >&2
    return "$error_status"
  }
  tmp_cert="$tmp_dir/leaf.pem"
  tmp_response="$tmp_dir/response"
  tmp_errors="$tmp_dir/errors"
  tmp_chain_cert="$tmp_dir/chain.pem"

  local tls_status=0
  openssl s_client \
      -connect "${domain}:${port}" \
      -servername "$domain" \
      -showcerts </dev/null > "$tmp_response" 2> "$tmp_errors" || tls_status=$?

  if (( tls_status != 0 )); then
    if grep -Eiq 'BIO_lookup|name or service not known|nodename nor servname|unknown host|no address associated|connect:errno|connection refused|connection timed out|network is unreachable|no route to host' "$tmp_errors"; then
      echo "Error: DNS or connection failure for ${domain}:${port}." >&2
    else
      echo "Error: TLS handshake failure for ${domain}:${port}." >&2
    fi
    return "$error_status"
  fi

  awk '/^-----BEGIN CERTIFICATE-----$/ { if (!found) { found=1; printing=1 } }
       printing { print }
       /^-----END CERTIFICATE-----$/ && printing { exit }' "$tmp_response" > "$tmp_cert"
  if [[ ! -s "$tmp_cert" ]]; then
    echo "Error: no certificate received from ${domain}:${port}." >&2
    return "$error_status"
  fi

  if ! openssl x509 -in "$tmp_cert" -noout >/dev/null 2>&1; then
    echo "Error: invalid certificate received from ${domain}:${port}." >&2
    return "$error_status"
  fi

  _sslcheck_read_dates() {
    not_before="$(openssl x509 -in "$tmp_cert" -noout -startdate 2>/dev/null | sed 's/^notBefore=//')"
    not_after="$(openssl x509 -in "$tmp_cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
    start_epoch="$(TZ=UTC LC_ALL=C date -j -f '%b %e %T %Y' "${not_before% GMT}" '+%s' 2>/dev/null)"
    end_epoch="$(TZ=UTC LC_ALL=C date -j -f '%b %e %T %Y' "${not_after% GMT}" '+%s' 2>/dev/null)"
    now_epoch="$(date '+%s')"
    if [[ -n "$end_epoch" && -n "$now_epoch" ]]; then
      days_left=$(( (end_epoch - now_epoch) / 86400 ))
    fi
  }

  _sslcheck_dates() {
    printf "Valid from   : %s\n" "$not_before"
    printf "Valid until  : %s\n" "$not_after"

    if [[ -n "$days_left" ]]; then
      printf "Days left    : %s\n" "$days_left"
    else
      printf "Days left    : unable to calculate\n"
    fi
  }

  _sslcheck_domains() {
    local san dns_names

    san="$(openssl x509 -in "$tmp_cert" -noout -ext subjectAltName 2>/dev/null)"

    echo "Domains:"
    if [[ -n "$san" ]]; then
      dns_names="$(printf '%s\n' "$san" \
        | tail -n +2 \
        | tr ',' '\n' \
        | sed -nE 's/^[[:space:]]*DNS:([^[:space:]]+)[[:space:]]*$/  \1/p')"
      if [[ -n "$dns_names" ]]; then
        printf '%s\n' "$dns_names"
      else
        echo "  No DNS Subject Alternative Name found."
      fi
    else
      echo "  No Subject Alternative Name found."
    fi
  }

  _sslcheck_issuer() {
    local issuer
    issuer="$(openssl x509 -in "$tmp_cert" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    printf "Issuer       : %s\n" "$issuer"
  }

  _sslcheck_subject() {
    local subject
    subject="$(openssl x509 -in "$tmp_cert" -noout -subject 2>/dev/null | sed 's/^subject=//')"
    printf "Subject      : %s\n" "$subject"
  }

  _sslcheck_fingerprint() {
    local fingerprint
    fingerprint="$(openssl x509 -in "$tmp_cert" -noout -sha256 -fingerprint 2>/dev/null)" || return 1
    printf "SHA-256 fingerprint: %s\n" "${fingerprint#*=}"
  }

  _sslcheck_serial() {
    local serial
    serial="$(openssl x509 -in "$tmp_cert" -noout -serial 2>/dev/null)" || return 1
    printf "Serial       : %s\n" "${serial#*=}"
  }

  _sslcheck_chain() {
    local line position=0 in_cert=0 details
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "-----BEGIN CERTIFICATE-----" ]]; then
        if (( in_cert )); then
          echo "Error: invalid certificate in server chain." >&2
          return 1
        fi
        in_cert=1
        : > "$tmp_chain_cert"
      fi
      if (( in_cert )); then
        printf '%s\n' "$line" >> "$tmp_chain_cert"
        if [[ "$line" == "-----END CERTIFICATE-----" ]]; then
          details="$(openssl x509 -in "$tmp_chain_cert" -noout -subject -issuer -dates 2>/dev/null)" || {
            echo "Error: invalid certificate in server chain." >&2
            return 1
          }
          (( position += 1 ))
          if (( position == 1 )); then
            printf "Certificate %s (leaf):\n" "$position"
          else
            printf "\nCertificate %s (server-sent chain):\n" "$position"
          fi
          printf '%s\n' "$details" | sed -E 's/^/  /'
          in_cert=0
        fi
      fi
    done < "$tmp_response"
    if (( in_cert || position == 0 )); then
      echo "Error: incomplete certificate in server chain." >&2
      return 1
    fi
  }

  _sslcheck_health() {
    local host_result host_exit=0 host_option=-checkhost
    if [[ -z "$start_epoch" || -z "$end_epoch" || -z "$now_epoch" || -z "$days_left" ]]; then
      echo "Error: unable to parse certificate validity dates." >&2
      return 3
    fi

    if (( end_epoch <= now_epoch )); then
      health_status="EXPIRED"
      check_status=2
    elif (( start_epoch > now_epoch )); then
      health_status="NOT YET VALID"
      check_status=2
    elif (( days_left <= critical_days )); then
      health_status="CRITICAL"
      check_status=2
    elif (( days_left <= warning_days )); then
      health_status="WARNING"
      check_status=1
    else
      health_status="OK"
      check_status=0
    fi

    if [[ "$domain" == <->.<->.<->.<-> ]]; then
      host_option=-checkip
    fi
    host_result="$(LC_ALL=C openssl x509 -in "$tmp_cert" -noout "$host_option" "$domain" 2>/dev/null)" || host_exit=$?
    if (( host_exit == 0 )) && [[ "$host_result" == *"does match certificate"* ]]; then
      hostname_status="OK"
    elif [[ "$host_result" == *"does NOT match certificate"* ]]; then
      hostname_status="MISMATCH"
      check_status=3
      echo "Error: hostname mismatch for ${domain}." >&2
    else
      echo "Error: unable to validate certificate hostname." >&2
      return 3
    fi
    printf "Certificate  : %s\n" "$health_status"
    printf "Hostname     : %s\n" "$hostname_status"
    printf "Days left    : %s\n" "$days_left"
  }

  _sslcheck_read_dates

  if (( show_all )); then
    show_dates=1
    show_domains=1
    show_issuer=1
    show_subject=1
    show_serial=1
    show_fingerprint=1
    show_chain=1
  fi

  # No display option means summary mode.
  if (( show_dates == 0 && show_domains == 0 && show_cert == 0 && show_issuer == 0 && show_subject == 0 && show_fingerprint == 0 && show_serial == 0 && show_chain == 0 && show_check == 0 )); then
    printf "Domain       : %s\n" "$domain"
    _sslcheck_dates
    _sslcheck_issuer
    _sslcheck_subject
  else
    local section_printed=0

    if (( show_all )); then
      printf "Domain       : %s\n" "$domain"
      printf "Port         : %s\n" "$port"
      section_printed=1
    fi

    if (( show_dates )); then
      _sslcheck_dates
      section_printed=1
    fi

    if (( show_domains )); then
      (( section_printed )) && echo ""
      _sslcheck_domains
      section_printed=1
    fi

    if (( show_issuer )); then
      (( section_printed )) && echo ""
      _sslcheck_issuer
      section_printed=1
    fi

    if (( show_subject )); then
      (( section_printed )) && echo ""
      _sslcheck_subject
      section_printed=1
    fi

    if (( show_serial )); then
      (( section_printed )) && echo ""
      _sslcheck_serial || { echo "Error: unable to read certificate serial." >&2; return "$error_status"; }
      section_printed=1
    fi

    if (( show_fingerprint )); then
      (( section_printed )) && echo ""
      _sslcheck_fingerprint || { echo "Error: unable to read certificate fingerprint." >&2; return "$error_status"; }
      section_printed=1
    fi

    if (( show_chain )); then
      (( section_printed )) && echo ""
      _sslcheck_chain || return "$error_status"
      section_printed=1
    fi

    if (( show_check || show_all )); then
      (( section_printed )) && echo ""
      _sslcheck_health || return 3
      section_printed=1
    fi

    if (( show_cert )); then
      (( section_printed )) && echo ""
      cat "$tmp_cert"
    fi
  fi

  if (( show_check || show_all )); then
    return "$check_status"
  fi
)
