# Keep Command Line Tools without SwiftUI macros on the compatible SDK.
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
if [[ -z "${SDKROOT:-}" && "$(xcode-select -p)" == /Library/Developer/CommandLineTools && -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
export MACOSX_DEPLOYMENT_TARGET=13.0
