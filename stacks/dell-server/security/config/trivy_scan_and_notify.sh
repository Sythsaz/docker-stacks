#!/bin/bash
# Trivy Security Scanner & Discord Notifier
# This script is designed to run securely via a Docker Socket Proxy.
# It pulls the Webhook URL natively injected by Infisical.

DOCKER_HOST_API="http://monitoring-socket-proxy:2375"
WEBHOOK_URL="${DISCORD_WEBHOOK_URL}"

echo "[$(date -Iseconds)] Starting Trivy scan of running containers..."

# Clean up old reports so patched containers don't leave ghost files behind
rm -f /report/*_trivy-report.html

# Query the Docker Socket Proxy for running containers
IMAGES=$(curl -s "${DOCKER_HOST_API}/containers/json" | jq -r '.[].Image' | sort -u)

if [ -z "$IMAGES" ]; then
    echo "No running containers found."
    exit 0
fi

TOTAL_VULNS=0
REPORT_PAYLOAD=""

for image in $IMAGES; do
    echo "Scanning $image..."
    
    # Wipe the /tmp named volume to ensure old scratch files (e.g. from massive PyTorch layers) don't bloat the disk
    rm -rf /tmp/*
    
    # Point Trivy's Docker client to the socket proxy
    export DOCKER_HOST="tcp://monitoring-socket-proxy:2375"
    
    echo "Scanning $image for vulnerabilities..."
    rm -f /tmp/result.json
    trivy image --quiet --ignore-unfixed --ignorefile /.trivyignore --severity HIGH,CRITICAL --scanners vuln --format json -o /tmp/result.json "$image"
    
    # Check if results exist and parse
    if [ -f /tmp/result.json ]; then
        VULN_COUNT=$(jq '[.Results[]? | .Vulnerabilities[]?] | length' /tmp/result.json)
        
        if [ "$VULN_COUNT" -gt 0 ]; then
            TOTAL_VULNS=$((TOTAL_VULNS + VULN_COUNT))
            
            # Extract summary (top 5 unique vulnerabilities)
            SUMMARY=$(jq -r '[.Results[]? | .Vulnerabilities[]? | "- \(.VulnerabilityID) (\(.Severity)): \(.PkgName)"] | unique | .[0:5] | join("\n")' /tmp/result.json)
            
            REPORT_PAYLOAD="${REPORT_PAYLOAD}
**${image}** has ${VULN_COUNT} actionable vulnerabilities:
${SUMMARY}
"

            # Generate HTML report ONLY for vulnerable images
            # Replace both '/' and ':' with '_' for safe web/windows file names
            SAFE_IMAGE_NAME=$(echo "$image" | tr ':/' '_')
            echo "Generating HTML report for vulnerable image: $image..."
            
            # Note: The @/contrib path is explicitly absolute to ensure the docker image finds it
            trivy image --quiet \
              --ignore-unfixed \
              --ignorefile /.trivyignore \
              --severity HIGH,CRITICAL \
              --scanners vuln \
              --format template \
              --template "@/contrib/html.tpl" \
              -o "/report/${SAFE_IMAGE_NAME}_trivy-report.html" \
              "$image"
              
            echo "HTML report generated."
        else
            echo "Zero actionable vulnerabilities. Skipping HTML generation."
        fi
    fi
    
    # Clear the fanal analysis cache for this image to prevent the tmpfs from filling up over many images.
    # We do NOT use --all because we want to keep the downloaded vulnerability DB.
    trivy clean --scan-cache
done

if [ "$TOTAL_VULNS" -gt 0 ]; then
    echo "Found $TOTAL_VULNS actionable vulnerabilities. Compiling report..."

    if [ -n "$WEBHOOK_URL" ] && [ "$WEBHOOK_URL" != "null" ]; then
        echo "Sending notification via Infisical-injected webhook..."
        FULL_MSG="🚨 **Trivy Security Scan Alert** 🚨
Found **${TOTAL_VULNS}** high/critical vulnerabilities with available fixes in running containers.
${REPORT_PAYLOAD}"
        MAX_CHUNK_CHARS=1900
        MAX_CHUNKS=5
        TRUNC_NOTE="... (truncated — see /report/*_trivy-report.html for full details)"

        CHUNKS=()
        CUR=""
        TRUNCATED=0
        while IFS= read -r line; do
            # Hard-cap any single unusually long line so a chunk never exceeds Discord limits
            if [ "${#line}" -gt "$MAX_CHUNK_CHARS" ]; then
                line="${line:0:$((MAX_CHUNK_CHARS - 3))}..."
            fi
            if [ -z "$CUR" ]; then
                CUR="$line"
            elif [ "$(( ${#CUR} + 1 + ${#line} ))" -le "$MAX_CHUNK_CHARS" ]; then
                CUR="${CUR}
${line}"
            else
                if [ "${#CHUNKS[@]}" -ge "$((MAX_CHUNKS - 1))" ]; then
                    TRUNCATED=1
                    break
                fi
                CHUNKS+=("$CUR")
                CUR="$line"
            fi
        done <<< "$FULL_MSG"

        if [ "$TRUNCATED" -eq 1 ]; then
            if [ "$(( ${#CUR} + 1 + ${#TRUNC_NOTE} ))" -gt 1950 ]; then
                CUR="${CUR:0:$((1950 - 1 - ${#TRUNC_NOTE}))}"
            fi
            CUR="${CUR}
${TRUNC_NOTE}"
        fi
        [ -n "$CUR" ] && CHUNKS+=("$CUR")

        WEBHOOK_FAILED=0
        CHUNK_IDX=0
        for chunk in "${CHUNKS[@]}"; do
            CHUNK_IDX=$((CHUNK_IDX + 1))
            JSON_PAYLOAD=$(jq -n --arg content "$chunk" '{content: $content}')
            RESP=$(curl -sS -w "\n%{http_code}" -H "Content-Type: application/json" -d "$JSON_PAYLOAD" "$WEBHOOK_URL" || printf '\n000')
            HTTP_CODE=$(printf '%s\n' "$RESP" | tail -n 1)
            RESP_BODY=$(printf '%s\n' "$RESP" | sed '$d')
            if [[ "$HTTP_CODE" =~ ^2[0-9]{2}$ ]]; then
                echo "Webhook chunk ${CHUNK_IDX}/${#CHUNKS[@]} sent (HTTP ${HTTP_CODE})."
            else
                echo "[ERROR] Discord webhook chunk ${CHUNK_IDX}/${#CHUNKS[@]} returned HTTP ${HTTP_CODE}: ${RESP_BODY}" >&2
                WEBHOOK_FAILED=1
            fi
            if [ "$CHUNK_IDX" -lt "${#CHUNKS[@]}" ]; then
                sleep 1
            fi
        done
        if [ "$WEBHOOK_FAILED" -ne 0 ]; then
            exit 1
        fi
    else
        echo "Warning: DISCORD_WEBHOOK_URL is not set or empty. Cannot send Discord notification."
    fi
else
    echo "No actionable vulnerabilities found. Your infrastructure is secure."
fi
