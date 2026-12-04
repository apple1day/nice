#!/usr/bin/env bash
# Build and validate one APK channel. Existing installations keep their identity.
set -euo pipefail
if [[ -n "${NICE_MOBILE_STORE_FILE:-}" && "$NICE_MOBILE_STORE_FILE" != /* ]]; then
  export NICE_MOBILE_STORE_FILE="$PWD/$NICE_MOBILE_STORE_FILE"
fi
cd -- "$(dirname -- "$0")"

channel=${1:-preview}
[[ $# -le 1 ]] || { echo 'Usage: ./build-apk.sh [preview|downloads|mobile]' >&2; exit 1; }
gradle_args=(--stacktrace)
package_args=(package --channel "$channel")
case "$channel" in
  preview)
    tasks=(:app:assembleDebug :app:testDebugUnitTest)
    apk=app/build/outputs/apk/debug/app-debug.apk
    ;;
  downloads|mobile)
    [[ -n "${NICE_MOBILE_STORE_FILE:-}" && -n "${NICE_MOBILE_STORE_PASS:-}" ]] || {
      echo 'A compatible update needs the original NICE_MOBILE_STORE_FILE and NICE_MOBILE_STORE_PASS.' >&2
      echo 'For a separate preview installation, use: ./build-apk.sh preview' >&2
      exit 1
    }
    if [[ "$channel" == downloads ]]; then
      gradle_args+=(-PstandaloneDownloads)
      package_args+=(--previous-apk releases/1.3.12/NiceVideos-Android-1.3.12.apk)
    else
      package_args+=(--previous-apk NiceVideos-Mobile.apk)
    fi
    tasks=(:app:assembleMobile :app:testMobileUnitTest)
    apk=app/build/outputs/apk/mobile/app-mobile.apk
    ;;
  *) echo 'Usage: ./build-apk.sh [preview|downloads|mobile]' >&2; exit 1 ;;
esac

platform=$(uname -s)
jdk_problem='No working JDK was found.'
java_help() {
  printf '%s\n' "$1" 'This build needs a full JDK 17–23; JDK 17 is recommended.' >&2
  if [[ "$platform" == Darwin ]]; then
    cat >&2 <<'HELP'
On macOS with Homebrew, install JDK 17 and select it in this terminal:
  brew install --cask temurin@17
  export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
  export PATH="$JAVA_HOME/bin:$PATH"
Then run the same build command again.
HELP
  else
    echo 'Install JDK 17, set JAVA_HOME to its directory, and add "$JAVA_HOME/bin" to PATH.' >&2
  fi
}

java_major() {
  local value="$1"
  value=${value#1.}
  value=${value%%.*}
  value=${value%%-*}
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$value"
}

check_jdk() {
  local java_command="$1" javac_command="$2" java_text javac_text runtime_major compiler_major
  [[ -n "$java_command" && -x "$java_command" && -n "$javac_command" && -x "$javac_command" ]] || {
    jdk_problem='Both java and javac must be executable; a JRE alone is not enough.'; return 1;
  }
  # macOS /usr/bin/java exists even without a runtime. Actually run both tools.
  java_text=$("$java_command" -version 2>&1) || {
    jdk_problem="Java could not start: $java_command"; return 1;
  }
  javac_text=$("$javac_command" -version 2>&1) || {
    jdk_problem="The Java compiler could not start: $javac_command"; return 1;
  }
  runtime_major=$(java_major "$(printf '%s\n' "$java_text" | awk '/^(openjdk|java) / {gsub(/"/, ""); print ($2 == "version" ? $3 : $2); exit}')") || {
    jdk_problem='Could not determine the Java runtime version.'; return 1;
  }
  compiler_major=$(java_major "$(printf '%s\n' "$javac_text" | awk '$1 == "javac" {print $2; exit}')") || {
    jdk_problem='Could not determine the Java compiler version.'; return 1;
  }
  # AGP 8.x requires 17+. Gradle 8.11.1 supports running on Java through 23:
  # https://docs.gradle.org/8.11.1/userguide/compatibility.html
  if [[ "$runtime_major" -lt 17 || "$runtime_major" -gt 23 ]]; then
    jdk_problem="Java $runtime_major is unsupported by this Android/Gradle configuration."; return 1
  fi
  if [[ "$runtime_major" != "$compiler_major" ]]; then
    jdk_problem="java ($runtime_major) and javac ($compiler_major) belong to different JDK versions."; return 1
  fi
}

if [[ -n "${JAVA_HOME:-}" ]]; then
  if ! check_jdk "$JAVA_HOME/bin/java" "$JAVA_HOME/bin/javac"; then
    java_help "JAVA_HOME is set but unusable: $JAVA_HOME. $jdk_problem"
    exit 1
  fi
else
  if [[ "$platform" == Darwin ]]; then
    candidate=''
    if [[ -x /usr/libexec/java_home ]]; then
      candidate=$(/usr/libexec/java_home -v 17 2>/dev/null) || candidate=''
    fi
    if [[ -n "$candidate" ]] && check_jdk "$candidate/bin/java" "$candidate/bin/javac"; then
      export JAVA_HOME="$candidate"
    else
      # Homebrew openjdk@17 may not yet be registered with java_home.
      for candidate in /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home \
                       /usr/local/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home; do
        if check_jdk "$candidate/bin/java" "$candidate/bin/javac"; then
          export JAVA_HOME="$candidate"
          break
        fi
      done
    fi
  fi
  if [[ -z "${JAVA_HOME:-}" ]] && ! check_jdk "$(command -v java || true)" "$(command -v javac || true)"; then
    java_help "$jdk_problem"
    exit 1
  fi
fi
if [[ -n "${JAVA_HOME:-}" ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi

if ! command -v python3 >/dev/null 2>&1 || ! python3 --version >/dev/null 2>&1; then
  echo 'Python 3 is required to verify and package the APK.' >&2
  if [[ "$platform" == Darwin ]]; then echo 'Install it with: brew install python' >&2; fi
  exit 1
fi

version=$(python3 tools/apk_release.py version | awk -F= '$1 == "VERSION_NAME" {print $2}')
[[ -n "$version" ]]
./gradlew "${gradle_args[@]}" "${tasks[@]}"
output="app/build/distributions/$version-$channel"
python3 tools/apk_release.py "${package_args[@]}" --apk "$apk" --output-dir "$output"
printf '\nVerified APK, release.json and SHA256SUMS: %s/%s\n' "$PWD" "$output"
