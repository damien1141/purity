# run.sh — commit this next to install.sh
#!/usr/bin/env bash
set -euo pipefail
bash -n "$(dirname "$0")/install.sh" || { echo "parse check failed — do not run" >&2; exit 1; }
bash -n "$(dirname "$0")/extra/newservice.sh" || { echo "newservice parse check failed — do not run" >&2; exit 1; }
bash -n "$(dirname "$0")/extra/purity-post-install.sh" || { echo "post-install parse check failed — do not run" >&2; exit 1; }
chmod +x install.sh
exec "$(dirname "$0")/install.sh" "$@"