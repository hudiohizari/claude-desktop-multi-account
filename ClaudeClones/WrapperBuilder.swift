import AppKit

/// Creates, moves and removes the .app wrapper that launches Claude on one profile.
protocol CloneProvisioning {
    func provision(_ clone: Clone) throws
    func move(_ clone: Clone, to newPath: String) throws
    func remove(_ clone: Clone, includingProfile: Bool)
}

/// Draws the launcher icon. A protocol because tests stub it out; rendering an icon
/// per provision would slow them down and needs a window server.
protocol IconRendering {
    func badge(_ clone: Clone)
}

/// Registers a bundle with LaunchServices. Stubbed in tests so they never touch the
/// real LaunchServices database.
protocol BundleRegistering {
    func register(_ path: String)
    func unregister(_ path: String)
}

struct AppWrapperBuilder: CloneProvisioning {
    var icons: IconRendering = IconBadger()
    var launchServices: BundleRegistering = BundleRegistrar()

    func provision(_ clone: Clone) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: clone.appPath + "/Contents/MacOS",
                               withIntermediateDirectories: true)
        try fm.createDirectory(atPath: clone.profileDir, withIntermediateDirectories: true)

        try infoPlist(clone).write(toFile: clone.appPath + "/Contents/Info.plist",
                                   atomically: true, encoding: .utf8)
        let runner = clone.appPath + "/Contents/MacOS/run"
        try runScript(clone).write(toFile: runner, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runner)

        icons.badge(clone)
        launchServices.register(clone.appPath)
    }

    func move(_ clone: Clone, to newPath: String) throws {
        launchServices.unregister(clone.appPath)
        try? FileManager.default.removeItem(atPath: newPath)
        try FileManager.default.moveItem(atPath: clone.appPath, toPath: newPath)
    }

    func remove(_ clone: Clone, includingProfile: Bool) {
        launchServices.unregister(clone.appPath)
        try? FileManager.default.removeItem(atPath: clone.appPath)
        if includingProfile { try? FileManager.default.removeItem(atPath: clone.profileDir) }
    }

    // Two keys here are load-bearing:
    //
    // No LSEnvironment. macOS 26 refuses to launch a bundle that declares one
    // (_LSOpenURLsWithCompletionHandler error -54, before the executable runs), so
    // the home override is exported inside the script instead.
    //
    // LSArchitecturePriority arm64. The executable is a shell script, so
    // LaunchServices finds no Mach-O header to read an architecture from and starts
    // the app as x86_64; `exec` then inherits that, and Claude runs translated under
    // Rosetta, which renders a blank window and stalls the main process for seconds
    // at a time. On an Intel Mac this key is simply ignored.
    private func infoPlist(_ clone: Clone) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" \
        "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleExecutable</key><string>run</string>
          <key>CFBundleIdentifier</key><string>\(clone.bundleID)</string>
          <key>CFBundleName</key><string>\(clone.displayName)</string>
          <key>CFBundleDisplayName</key><string>\(clone.displayName)</string>
          <key>CFBundlePackageType</key><string>APPL</string>
          <key>CFBundleShortVersionString</key><string>1.0</string>
          <key>LSMinimumSystemVersion</key><string>12.0</string>
          <key>LSArchitecturePriority</key><array><string>arm64</string></array>
        </dict></plist>
        """
    }

    private func runScript(_ clone: Clone) -> String {
        """
        #!/bin/bash
        # Isolation rides on CFFIXED_USER_HOME, not CLAUDE_USER_DATA_DIR. Packaged
        # Claude (>= 1.34493, Aug 2026) deletes CLAUDE_USER_DATA_DIR at startup unless
        # a signed developer token is present, so that variable no longer redirects
        # anything. Overriding CoreFoundation's home does: Claude's userData then lands
        # in $CFFIXED_USER_HOME/Library/Application Support/Claude. HOME is left alone
        # so the in-app Claude Code and Cowork still see the real ~.
        export CFFIXED_USER_HOME="\(clone.profileDir)"
        mkdir -p "$CFFIXED_USER_HOME/Library"

        # The keychain search follows CFFIXED_USER_HOME too, and an empty home has no
        # keychain, so Claude stops at a "Keychain Not Found" prompt. Link the real
        # login keychain in. The Safe Storage key is then shared, but each profile
        # still only decrypts its own cookies, which live in the redirected userData.
        [ -L "$CFFIXED_USER_HOME/Library/Keychains" ] || ln -s "$HOME/Library/Keychains" "$CFFIXED_USER_HOME/Library/Keychains"

        # The JVM and Foundation resolve ~ through CFFIXED_USER_HOME as well, so a
        # Gradle, Kotlin/Native, SwiftPM or xcodebuild run from the in-app Claude Code
        # would cache a second copy of everything in the profile. Mirror the real home
        # with links and keep only Claude's own entries in the profile.
        # A tool first run while the clone was open still makes a real folder here;
        # the next launch moves it to the real home, merging into the real folder when
        # there is one, and links it. A file the real folder already has is never
        # overwritten: it stays in the profile, and so does its folder.
        stays_local() {
          case "$1" in
            Library|Library/Application\\ Support|Library/Caches|Library/HTTPStorages|Library/Logs) return 0 ;;
            Library/Application\\ Support/Claude|Library/Logs/Claude|Library/*/com.anthropic.claudefordesktop*) return 0 ;;
            Library/*/crashpad_handler|.claude-instances|.instance.pid|.DS_Store|*/.DS_Store) return 0 ;;
          esac
          return 1
        }
        mirror() {
          local rel=$1 src=$HOME${1:+/$1} entry name path
          mkdir -p "$CFFIXED_USER_HOME/$rel"
          for entry in "$src"/* "$src"/.[!.]*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            name=${entry##*/}
            path=${rel:+$rel/}$name
            stays_local "$path" && continue
            [ -e "$CFFIXED_USER_HOME/$path" ] || [ -L "$CFFIXED_USER_HOME/$path" ] \\
              || ln -s "$entry" "$CFFIXED_USER_HOME/$path"
          done
        }
        merge() {
          local from=$1 to=$2 file
          find "$from" -name .DS_Store -delete
          (cd "$from" && find . ! -type d -print0) | while IFS= read -r -d '' file; do
            [ -e "$to/$file" ] || [ -L "$to/$file" ] && continue
            mkdir -p "$to/${file%/*}" && mv "$from/$file" "$to/$file"
          done
          find "$from" -depth -type d -empty -delete
        }
        adopt() {
          local rel=$1 entry path
          for entry in "$CFFIXED_USER_HOME${1:+/$1}"/* "$CFFIXED_USER_HOME${1:+/$1}"/.[!.]*; do
            [ -e "$entry" ] && [ ! -L "$entry" ] || continue
            path=${rel:+$rel/}${entry##*/}
            stays_local "$path" && continue
            if [ ! -e "$HOME/$path" ]; then mv "$entry" "$HOME/$path" || continue
            elif [ -d "$entry" ] && [ -d "$HOME/$path" ]; then merge "$entry" "$HOME/$path"
            fi
            [ -e "$entry" ] || ln -s "$HOME/$path" "$entry"
          done
        }
        prepare_home() {
          local rel
          for rel in "" Library "Library/Application Support" Library/Caches Library/HTTPStorages Library/Logs; do
            mirror "$rel"
            adopt "$rel"
          done
        }

        pidfile="$CFFIXED_USER_HOME/.instance.pid"

        # Already running: focus it. Two processes on one profile leave the second
        # signed out, so never launch a second one.
        if [ -f "$pidfile" ]; then
          pid=$(cat "$pidfile")
          if ps -p "$pid" -o command= 2>/dev/null | grep -q 'Claude.app/Contents/MacOS/Claude'; then
            osascript -e "tell application \\"System Events\\" to set frontmost of \
        (first process whose unix id is $pid) to true" >/dev/null 2>&1
            exit 0
          fi
        fi

        # Only once no instance is running, so adopt never moves a folder in use.
        prepare_home
        echo $$ > "$pidfile"
        exec \(Paths.claudeBinary) "$@"

        """
    }
}

/// Claude ships its icon in Assets.car, so there is no .icns to copy - render the
/// live icon and badge it with the clone number.
struct IconBadger: IconRendering {
    func badge(_ clone: Clone) {
        let size = NSSize(width: 512, height: 512)
        let image = NSImage(size: size)
        image.lockFocus()
        NSWorkspace.shared.icon(forFile: Paths.claudeApp)
            .draw(in: NSRect(origin: .zero, size: size))

        let diameter: CGFloat = 200
        let circle = NSRect(x: size.width - diameter - 12, y: 12, width: diameter, height: diameter)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: circle).fill()
        NSColor.black.withAlphaComponent(0.85).setStroke()
        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 4, dy: 4))
        ring.lineWidth = 8
        ring.stroke()

        let label = clone.badgeText as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: diameter * 0.58, weight: .bold),
            .foregroundColor: NSColor.black,
        ]
        let textSize = label.size(withAttributes: attributes)
        label.draw(at: NSPoint(x: circle.midX - textSize.width / 2,
                               y: circle.midY - textSize.height / 2),
                   withAttributes: attributes)
        image.unlockFocus()

        NSWorkspace.shared.setIcon(image, forFile: clone.appPath, options: [])
    }
}

struct BundleRegistrar: BundleRegistering {
    func register(_ path: String) { run(["-f", path]) }
    func unregister(_ path: String) { run(["-u", path]) }

    private func run(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Paths.lsregister)
        process.arguments = arguments
        try? process.run()
        process.waitUntilExit()
    }
}
