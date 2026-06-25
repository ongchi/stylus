#!/bin/sh
swiftc -framework Cocoa -framework ApplicationServices -F /System/Library/PrivateFrameworks -framework MultitouchSupport "/Users/chii/Documents/GitHub/Utils/sytlus/main.swift" -o "/Users/chii/Documents/GitHub/Utils/sytlus/stylus-spike"
