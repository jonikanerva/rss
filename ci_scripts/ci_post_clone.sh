#!/bin/sh
# Xcode Cloud runs this script after the clone, once for each action
# (STACK.md § 3 → Xcode Cloud). A nonzero exit fails the action.
set -eu

echo "ci_post_clone: platform=${CI_PRODUCT_PLATFORM:-} scheme=${CI_XCODE_SCHEME:-} action=${CI_XCODEBUILD_ACTION:-}"

# The lint covers the whole repository, so only the action of the Mac unit
# tests runs it. A renamed scheme needs the same name here.
if [ "${CI_XCODE_SCHEME:-}" != "FeederCloudTests" ] || [ "${CI_XCODEBUILD_ACTION:-}" = "test-without-building" ]; then
  echo "ci_post_clone: no lint in this action"
  exit 0
fi

cd "$CI_PRIMARY_REPOSITORY_PATH"
make lint
