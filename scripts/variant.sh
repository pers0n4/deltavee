#!/bin/sh
# Shared by bundle.sh and install.sh. The dev variant differs from the release app in bundle
# identifier, name, .app path and data folder so both can be installed and run at the same time.
# The default stays release because the README documents the scripts for source installs.
APP_VARIANT="${APP_VARIANT:-release}"
case "$APP_VARIANT" in
dev)
	APP_NAME="Deltavee Dev"
	BUNDLE_ID=dev.pers0n4.deltavee.dev # Also in Paths.applicationSupport (Sources/DeltaveeCore/Models.swift).
	;;
release)
	APP_NAME=Deltavee
	BUNDLE_ID=dev.pers0n4.deltavee
	;;
*)
	printf '%s: APP_VARIANT "%s" is not supported; set it to dev or release\n' "${0##*/}" "$APP_VARIANT" >&2
	exit 1
	;;
esac
export APP_VARIANT APP_NAME BUNDLE_ID
