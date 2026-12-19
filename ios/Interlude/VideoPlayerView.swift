import AVKit
import SwiftUI
import UIKit

@MainActor
struct VideoPlayerView: View {
    let playback: Playback
    @ObservedObject var pictureInPicture: VideoPictureInPicture
    let fullscreen: Bool
    let toggleFullscreen: () -> Void
    let minimize: (() -> Void)?
    let openSettings: () -> Void
    let openSubtitles: () -> Void
    let playNext: () -> Void
    let roomControls: Bool
    let voiceAvailable: Bool
    let voiceJoined: Bool
    let microphoneOn: Bool
    let microphoneBusy: Bool
    let toggleMicrophone: () -> Void
    let openRoom: () -> Void
    let changeSource: () -> Void
    let closeVideo: () -> Void
    let openEpisodes: (() -> Void)?
    let openInSight: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var awake = true
    @State private var locked = false
    @State private var moreControls = false
    @State private var speedChoices = false
    @State private var remainingClock = false
    @State private var promptHovered = false
    @State private var hideControls: Task<Void, Never>?
    @State private var scrub: Double?
    @State private var scrubGeneration: Int?
    @GestureState private var scrubbing = false
    @State private var scrubImage: CGImage?
    @State private var scrubPreviewTask: Task<Void, Never>?
    @State private var jump: Int = 0
    @State private var jumpTarget: Double?
    @State private var clearJump: Task<Void, Never>?
    @State private var hudText: String?
    @State private var clearHud: Task<Void, Never>?
    @State private var floatingReaction: WatchRoom.ReactionBurst?
    @State private var clearReaction: Task<Void, Never>?
    @State private var chatToast: WatchRoom.ChatToast?
    @State private var clearChatToast: Task<Void, Never>?
    @State private var brightness: CGFloat = 0.5

    private var chromeVisible: Bool { !locked && (voiceOverEnabled || moreControls || speedChoices || awake || !playback.isPlaying || playback.finished || scrub != nil) }
    private var bottomInset: CGFloat { chromeVisible ? (fullscreen ? 112 : 66) : 16 }

    var body: some View {
        ZStack(alignment: .bottom) {
            VideoSurface(playback: playback, compatibilitySurface: playback.compatibility?.surface,
                         videoFill: playback.videoFill,
                         pictureInPicture: pictureInPicture,
                         locked: locked,
                         fullscreen: fullscreen,
                         tap: toggleControls,
                         jump: jumpBy,
                         hover: wake,
                         pinch: { fill in
                             playback.toggleVideoFill(fill)
                             haptic(.light)
                             showHud(fill ? "Zoomed to fill" : "Original fit")
                         },
                         verticalDrag: handleVerticalDrag)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            if playback.error.isEmpty, !playback.captionText.isEmpty {
                VideoCaptionLayer(text: playback.captionText, style: playback.captionStyle)
                    .padding(.bottom, chromeVisible ? (fullscreen ? 104 : 58) : 0)
                    .allowsHitTesting(false)
            }

            if !playback.error.isEmpty {
                VStack(spacing: 8) {
                    Text(playback.error).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
                    ViewThatFits(in: .horizontal) {
                        HStack { recoveryActions }
                        VStack { recoveryActions }
                    }.buttonStyle(.bordered)
                }
                .padding(14).background(.black.opacity(0.86), in: .rect(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center).padding(.horizontal, 20)
            }

            if playback.opening && playback.error.isEmpty && !pictureInPicture.active && (!chromeVisible || playback.duration == 0) {
                ProgressView(playback.duration == 0 ? "Opening video…" : "Buffering…")
                    .tint(.white).controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
            }

            if playback.boosting {
                Label("2× speed", systemImage: "forward.fill").font(.caption.bold())
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 1))
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 14).allowsHitTesting(false)
            }

            if let hudText, !playback.boosting {
                Text(hudText).font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 56).allowsHitTesting(false)
            }

            if locked && (awake || voiceOverEnabled) && !pictureInPicture.active {
                Button {
                    locked = false
                    haptic(.light)
                    wake()
                    showHud("Controls unlocked")
                } label: {
                    Label("Unlock controls", systemImage: "lock.open.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .background(Color.black.opacity(0.45), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 28)
            }

            if chromeVisible && !pictureInPicture.active {
                Group {
                    // Fullscreen dims the whole picture behind the controls instead of edge gradients.
                    if fullscreen {
                        Color.black.opacity(0.5).allowsHitTesting(false)
                        brightnessSlider
                    }
                    VStack(spacing: 0) {
                        topBar
                        Spacer(minLength: 0)
                        if playback.error.isEmpty { transport }
                    }
                    if playback.error.isEmpty && !playback.boosting && scrub == nil && (!playback.opening || playback.duration > 0) { primaryPlayback }
                }
                .transition(.opacity)
            }

            if let resumed = playback.resumedFrom, !locked, !pictureInPicture.active, playback.error.isEmpty {
                HStack(spacing: 10) {
                    Text("Resumed at \(Self.timeText(resumed))")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                    Button("Start over") {
                        haptic(.light)
                        playback.startOver()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .background(Color.black.opacity(0.48), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 1))
                .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                .padding(.leading, 14).padding(.bottom, bottomInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
            }

            if let burst = floatingReaction, !pictureInPicture.active {
                Text("\(burst.emoji)  \(burst.author)")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 56).padding(.trailing, 16)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let toast = chatToast, !pictureInPicture.active {
                Button {
                    chatToast = nil
                    openRoom()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(toast.author).font(.caption2.bold()).foregroundStyle(Color.accentColor)
                        Text(toast.text).font(.caption).foregroundStyle(.white).lineLimit(2)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                    .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 260, alignment: .trailing)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 56).padding(.trailing, 14)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let scrub {
                VStack(spacing: 6) {
                    if let scrubImage {
                        Image(decorative: scrubImage, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 176, height: 99)
                            .clipShape(.rect(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.28), lineWidth: 1))
                            .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
                    }
                    VStack(spacing: 2) {
                        Text(Self.timeText(scrub))
                            .font(.subheadline.monospacedDigit().weight(.bold))
                        if let chapter = chapterAt(scrub) {
                            Text(chapter.title).font(.caption2).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.82), in: Capsule())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .allowsHitTesting(false).accessibilityHidden(true)
            }

            if jump != 0 && scrub == nil {
                Label("\(abs(jump))s", systemImage: jump < 0 ? "gobackward" : "goforward")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity,
                                       alignment: jump < 0 ? .leading : .trailing)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }

            if hasPrompt && !locked && !pictureInPicture.active && playback.error.isEmpty {
                prompts.padding(.trailing, 14).padding(.bottom, bottomInset)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .foregroundStyle(.white)
        .confirmationDialog("Playback options", isPresented: $moreControls) {
            // Inline, Episodes is a button under the video.
            if fullscreen, let openEpisodes { Button("Episodes", action: openEpisodes) }
            if let openInSight { Button("InSight", action: openInSight) }
            if roomControls { Button("Watch Together", action: openRoom) }
            if playback.opening && !playback.retrying { Button("Retry playback") { Task { await playback.retry() } } }
            Button("Replay with captions") { showHud(playback.whatDidTheySay()) }
            if playback.compatibility == nil && pictureInPicture.possible {
                Button("Picture in Picture", action: pictureInPicture.start)
            }
            Button(playback.videoFill ? "Original fit" : "Fill screen") { playback.toggleVideoFill() }
            if !fullscreen { Button("Lock controls") { locked = true; wake() } }
            Button("Change source", action: changeSource)
            Button("Playback settings", action: openSettings)
            Button("Close video", role: .destructive, action: closeVideo)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Playback speed", isPresented: $speedChoices) {
            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { value in
                Button((value == 1 ? "Normal (1×)" : Self.speedText(value)) + (playback.speed == value ? " ✓" : "")) {
                    playback.setSpeed(value)
                    wake()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: chromeVisible)
        .onAppear { if playback.isPlaying { wake() } }
        .onChange(of: playback.isPlaying) { _, playing in if playing { wake() } }
        .onChange(of: playback.generation) {
            scrub = nil
            scrubImage = nil
            scrubPreviewTask?.cancel()
            wake()
        }
        .onChange(of: scrubbing) { _, dragging in
            if !dragging {
                scrub = nil
                scrubGeneration = nil
            }
        }
        .onChange(of: hasPrompt) { _, shown in if !shown { promptHovered = false } }
        .task(id: playback.resumedFrom) {
            guard playback.resumedFrom != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { playback.dismissResumePrompt() }
        }
        .onChange(of: playback.room.latestReaction) { _, burst in
            guard let burst else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { floatingReaction = burst }
            clearReaction?.cancel()
            clearReaction = Task {
                try? await Task.sleep(for: .milliseconds(2200))
                if !Task.isCancelled {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { floatingReaction = nil }
                }
            }
        }
        .onChange(of: playback.room.latestChat) { _, incoming in
            guard let incoming else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { chatToast = incoming }
            clearChatToast?.cancel()
            clearChatToast = Task {
                try? await Task.sleep(for: .milliseconds(4500))
                if !Task.isCancelled {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { chatToast = nil }
                }
            }
        }
        .onChange(of: scrub) { _, pos in
            scrubPreviewTask?.cancel()
            guard let pos else { scrubImage = nil; return }
            scrubPreviewTask = Task {
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled else { return }
                if let img = await playback.scrubThumbnail(at: pos), !Task.isCancelled {
                    scrubImage = img
                }
            }
        }
        .onDisappear { hideControls?.cancel(); clearJump?.cancel(); clearHud?.cancel(); clearReaction?.cancel(); clearChatToast?.cancel(); scrubPreviewTask?.cancel(); playback.endBoost() }
    }

    @ViewBuilder private var recoveryActions: some View {
        Button(playback.retrying ? "Reconnecting…" : "Retry") { Task { await playback.retry() } }
            .disabled(playback.retrying)
        Button("Change source", action: changeSource)
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            // Inline, the sheet around the video already shows Minimize and the title.
            if fullscreen {
                if let minimize {
                    chromeButton("chevron.backward", "Exit fullscreen", action: minimize)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(playback.selection?.media.title ?? playback.title)
                        .font(.subheadline.weight(.bold)).lineLimit(1)
                    if let ep = playback.selection?.label {
                        Text(ep).font(.caption2).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            if let sleep = playback.sleepRemainingLabel {
                Button {
                    wake()
                    openSettings()
                } label: {
                    Label(sleep, systemImage: "moon.zzz.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sleep timer \(sleep)")
            }
            if fullscreen {
                // Fullscreen: route, picture in picture and lock; everything else is in the row under the seek bar.
                AirPlayRouteButton().frame(width: 44, height: 44)
                if playback.compatibility == nil && pictureInPicture.possible {
                    chromeButton("pip.enter", "Picture in Picture", action: pictureInPicture.start)
                }
                chromeButton("lock.open", "Lock controls") {
                    locked = true
                    showHud("Controls locked")
                }
            } else {
                // Inline, the actions sit up here so the seek bar keeps its width on small iPhones.
                actionButtons
                chromeButton("ellipsis", "Playback options") { moreControls = true }
            }
        }
        .padding(.horizontal, fullscreen ? 16 : 8).padding(.top, fullscreen ? 8 : 4).padding(.bottom, 14)
        .background(fullscreen ? nil : LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))
    }

    private var hasPrompt: Bool {
        playback.offersNextEpisode || playback.recapTarget != nil || playback.introTarget != nil
    }

    private var prompts: some View {
        HStack(spacing: 6) {
            if playback.offersNextEpisode {
                if !playback.finished || playback.nextCountdown != nil {
                    prompt(playback.finished ? "Cancel autoplay" : "Watch credits", primary: false, action: playback.cancelNext)
                }
                let seconds = playback.nextCountdown ?? 0
                prompt(seconds > 0 ? "Next episode in \(seconds)s" : "Next episode", action: playNext)
            } else {
                prompt(playback.recapTarget != nil ? "Skip recap" : "Skip intro") {
                    haptic(.medium)
                    playback.skipSegment()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovering in
            promptHovered = hovering
            if !hovering && awake { wake() }
        }
    }

    private func prompt(_ title: String, primary: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption.weight(.semibold)).multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 2).frame(minHeight: 42)
                .foregroundStyle(Color.white)
                .background(primary ? Color.accentColor.blendedForVideo : Color.black.opacity(0.82), in: .rect(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }

    private func jumpBy(_ seconds: Int) {
        guard playback.duration > 0, playback.error.isEmpty, !playback.boosting else { return }
        haptic(.light)
        let target = max(0, min(playback.duration, (jumpTarget ?? playback.time) + Double(seconds)))
        jumpTarget = target
        playback.action("seek", time: target)
        jump = jump.signum() == seconds.signum() ? jump + seconds : seconds
        clearJump?.cancel()
        clearJump = Task {
            try? await Task.sleep(for: .milliseconds(750))
            if !Task.isCancelled { jump = 0; jumpTarget = nil }
        }
        if chromeVisible { wake() }
    }

    private func handleVerticalDrag(isLeft: Bool, value: CGFloat) {
        let clamped = max(0, min(1, value))
        if isLeft {
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                scene.screen.brightness = clamped
            }
            brightness = clamped
            showHud("Brightness \(Int((clamped * 100).rounded()))%")
        } else {
            playback.setVolume(Double(clamped))
            showHud("Volume \(Int((clamped * 100).rounded()))%")
        }
    }

    private func showHud(_ text: String) {
        hudText = text
        clearHud?.cancel()
        clearHud = Task {
            try? await Task.sleep(for: .milliseconds(1000))
            if !Task.isCancelled { hudText = nil }
        }
    }

    private func chapterAt(_ position: Double) -> VideoChapter? {
        playback.chapters.last { $0.start <= position }
    }

    private var primaryPlayback: some View {
        let big = fullscreen
        return HStack(spacing: big ? 0 : 22) {
            jumpButton("gobackward.10", "Back ten seconds", size: big ? 64 : 44) { jumpBy(-10) }
            if big { Spacer(minLength: 40) }
            Button {
                haptic(.light)
                wake()
                playback.action(playback.isPlaying && !playback.finished ? "pause" : "play")
            } label: {
                Image(systemName: playback.finished ? "arrow.counterclockwise" : playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: big ? 52 : 24, weight: big ? .regular : .semibold))
                    .frame(width: big ? 84 : 58, height: big ? 84 : 58)
                    .background(.black.opacity(big ? 0 : 0.55), in: Circle())
                    .contentShape(Circle())
            }.buttonStyle(.plain).accessibilityLabel(playback.finished ? "Replay" : playback.isPlaying ? "Pause" : "Play")
            if big { Spacer(minLength: 40) }
            jumpButton("goforward.10", "Forward ten seconds", size: big ? 64 : 44) { jumpBy(10) }
        }
        .frame(maxWidth: big ? 620 : nil)
        .padding(.horizontal, big ? 80 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func jumpButton(_ icon: String, _ title: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            wake()
            action()
        } label: {
            Image(systemName: icon).font(.system(size: size * (fullscreen ? 0.6 : 0.4), weight: fullscreen ? .regular : .semibold))
                .frame(width: size, height: size)
                .background(.black.opacity(fullscreen ? 0 : 0.4), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private var customScrubber: some View {
        let total = max(1, playback.duration)
        let current = min(total, max(0, scrub ?? playback.time))
        let buffered = min(total, max(current, playback.bufferedTime))
        let segs = playback.timelineSegments

        return GeometryReader { geo in
            let width = max(1, geo.size.width)
            let progressW = CGFloat(current / total) * width
            let bufferedW = CGFloat(buffered / total) * width
            let trackH: CGFloat = scrub != nil ? 7 : 4

            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(height: trackH)
                Capsule().fill(.white.opacity(0.45)).frame(width: bufferedW, height: trackH)
                if playback.duration > 0 {
                    ForEach([segs.recap, segs.intro, segs.credits].compactMap { $0 }, id: \.start) { seg in
                        let left = CGFloat(max(0, min(1, seg.start / total))) * width
                        let segW = max(3, CGFloat(max(0, min(1, (seg.end - seg.start) / total))) * width)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.orange.opacity(0.75))
                            .frame(width: segW, height: trackH)
                            .offset(x: left)
                    }
                }
                Capsule().fill(Color.accentColor).frame(width: progressW, height: trackH)
                if playback.duration > 0 {
                    ForEach(playback.chapters.dropFirst()) { chapter in
                        let tickX = CGFloat(max(0, min(1, chapter.start / total))) * width
                        Rectangle().fill(.black.opacity(0.7)).frame(width: 2, height: trackH + 1).offset(x: tickX)
                    }
                }
                Circle()
                    .fill(Color.accentColor)
                    .overlay(Circle().stroke(.white, lineWidth: 1.5))
                    .frame(width: scrub != nil ? 16 : 12, height: scrub != nil ? 16 : 12)
                    .offset(x: max(0, min(width - 12, progressW - (scrub != nil ? 8 : 6))))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($scrubbing) { _, active, _ in active = true }
                    .onChanged { value in
                        guard playback.duration > 0 else { return }
                        if scrubGeneration == nil { scrubGeneration = playback.generation }
                        guard scrubGeneration == playback.generation else { return }
                        let fraction = max(0, min(1, value.location.x / width))
                        scrub = Double(fraction) * playback.duration
                        wake()
                    }
                    .onEnded { value in
                        defer { scrub = nil; scrubGeneration = nil }
                        guard playback.duration > 0, scrubGeneration == playback.generation else { return }
                        let fraction = max(0, min(1, value.location.x / width))
                        let target = Double(fraction) * playback.duration
                        playback.action("seek", time: target)
                        wake()
                    }
            )
        }
        .frame(height: 28)
        .padding(.horizontal, 10)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { current }, set: { playback.action("seek", time: $0) }), in: 0...total) { Text("Position") }
        }
    }

    private var transport: some View {
        VStack(spacing: 0) {
            transportRow
            if fullscreen { labelRow }
        }
        .padding(.horizontal, fullscreen ? 20 : 3)
        .padding(.top, 18)
        .padding(.bottom, fullscreen ? 6 : 2)
        .background(fullscreen ? nil : LinearGradient(colors: [.clear, .black.opacity(0.84)], startPoint: .top, endPoint: .bottom))
        .onHover { hovering in if hovering { wake() } }
    }

    private var transportRow: some View {
        let pos = scrub ?? playback.time
        // Fullscreen shows only time left, like most streaming apps; tap to switch to the total.
        let remaining = fullscreen != remainingClock
        return HStack(spacing: 0) {
            if playback.opening && playback.duration > 0 {
                ProgressView().tint(.white).controlSize(.small).padding(.leading, 8)
                    .accessibilityLabel("Buffering video")
            }
            if !fullscreen {
                Text(Self.timeText(pos))
                    .font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
                    .padding(.leading, 10)
                    .accessibilityHidden(true)
            }
            customScrubber
            Button {
                remainingClock.toggle()
                wake()
            } label: {
                Text(remaining && playback.duration > 0 ? (fullscreen ? "" : "-") + Self.timeText(max(0, playback.duration - pos)) : Self.timeText(playback.duration))
                    .font(fullscreen ? .subheadline : .caption).monospacedDigit().lineLimit(1)
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.vertical, 12).padding(.trailing, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(remaining ? "Show total time" : "Show remaining time")
        }
    }

    /// Fullscreen: labelled actions under the seek bar.
    private var labelRow: some View {
        HStack(spacing: 18) {
            if !playback.room.connected {
                labelButton("gauge.with.dots.needle.33percent", "Speed (\(Self.speedText(playback.speed)))") {
                    speedChoices = true
                }
            }
            if let openEpisodes { labelButton("rectangle.stack", "Episodes", action: openEpisodes) }
            labelButton("captions.bubble", "Audio & Subtitles", action: openSubtitles)
                .foregroundStyle(playback.subtitlesEnabled ? Color.accentColor : Color.white)
            if playback.nextEpisode != nil && (!playback.room.connected || playback.room.hosts) {
                labelButton("forward.end", "Next Episode", action: playNext)
            }
            if roomControls && voiceAvailable && voiceJoined {
                labelButton(microphoneOn ? "mic.fill" : "mic.slash", microphoneOn ? "Mute" : "Unmute", action: toggleMicrophone)
                    .disabled(microphoneBusy)
            }
            labelButton("ellipsis.circle", "More") { moreControls = true }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 44)
    }

    private func labelItem(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 17))
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minHeight: 44).contentShape(Rectangle())
    }

    private func labelButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button {
            wake()
            action()
        } label: { labelItem(icon, title) }
        .buttonStyle(.plain)
    }

    private static func speedText(_ value: Float) -> String {
        value == 1 ? "1×" : value.formatted() + "×"
    }

    /// Fullscreen brightness slider on the left edge; the left-side vertical swipe moves it too.
    private var brightnessSlider: some View {
        VStack(spacing: 10) {
            Image(systemName: "sun.max").font(.system(size: 17, weight: .semibold))
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.3)).frame(width: 4)
                    Capsule().fill(.white).frame(width: 4, height: geo.size.height * brightness)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    wake()
                    let level = 1 - value.location.y / max(1, geo.size.height)
                    handleVerticalDrag(isLeft: true, value: level)
                })
            }
            .frame(width: 44, height: 116)
        }
        .accessibilityElement()
        .accessibilityLabel("Brightness")
        .accessibilityValue("\(Int((brightness * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            handleVerticalDrag(isLeft: true, value: brightness + (direction == .increment ? 0.1 : -0.1))
        }
        .padding(.leading, 22)
        .offset(y: -20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear {
            brightness = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.brightness ?? 0.5
        }
    }

    /// Voice, subtitles and fullscreen: top-right inline, end of the bottom row in fullscreen.
    @ViewBuilder private var actionButtons: some View {
        if roomControls && voiceAvailable {
            if voiceJoined {
                chromeButton(microphoneOn ? "mic.fill" : "mic.slash", microphoneOn ? "Mute microphone" : "Turn on microphone",
                             action: toggleMicrophone).disabled(microphoneBusy)
            } else {
                chromeButton("headphones", "Voice chat", action: openRoom)
            }
        }
        chromeButton("captions.bubble", "Subtitles", action: openSubtitles)
            .foregroundStyle(playback.subtitlesEnabled ? Color.accentColor : Color.white)
            .accessibilityValue(playback.subtitleSelectionLabel)
            .contextMenu {
                if playback.subtitlesEnabled || playback.findingSubtitles {
                    Button("Turn subtitles off", systemImage: "captions.bubble", action: playback.turnSubtitlesOff)
                }
                Button("Subtitle settings", systemImage: "slider.horizontal.3", action: openSubtitles)
            }
        chromeButton(fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                     fullscreen ? "Exit fullscreen" : "Fullscreen", action: toggleFullscreen)
    }

    private func chromeButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button {
            wake()
            action()
        } label: {
            Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func toggleControls() {
        if locked { wake(); return }
        if chromeVisible && playback.isPlaying {
            hideControls?.cancel()
            awake = false
        } else { wake() }
    }

    private func wake() {
        awake = true
        hideControls?.cancel()
        hideControls = Task {
            try? await Task.sleep(for: .milliseconds(2600))
            if !Task.isCancelled && !promptHovered && scrub == nil { awake = false }
        }
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private static func timeText(_ time: Double) -> String {
        let seconds = Int(max(0, min(time, 86_400)))
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = UIColor(Color.accentColor)
        picker.prioritizesVideoDevices = true
        picker.accessibilityLabel = "AirPlay and audio output"
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private extension Color {
    var blendedForVideo: Color {
        let base = UIColor(self)
        var red = CGFloat.zero, green = CGFloat.zero, blue = CGFloat.zero, alpha = CGFloat.zero
        guard base.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return .black.opacity(0.85) }
        return Color(red: red * 0.42, green: green * 0.42, blue: blue * 0.42)
    }
}

@MainActor
final class VideoPictureInPicture: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published private(set) var possible = false
    @Published private(set) var active = false
    var onRestore: (() -> Bool)?
    private var controller: AVPictureInPictureController?
    private var availability: NSKeyValueObservation?
    private weak var layer: AVPlayerLayer?
    private weak var pendingLayer: AVPlayerLayer?
    private var starting = false
    private var stopRequested = false

    func attach(to layer: AVPlayerLayer) {
        guard self.layer !== layer, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        // The expanded and fullscreen views each own a layer. Keep the one in use by the system.
        if starting || active || controller?.isPictureInPictureActive == true {
            pendingLayer = layer
            return
        }
        self.layer = layer
        pendingLayer = nil
        availability = nil
        possible = false
        controller?.delegate = nil
        controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        availability = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] observed, change in
            let possible = change.newValue ?? false
            Task { @MainActor in
                if let self, self.controller === observed { self.possible = possible }
            }
        }
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible, !starting, !active else { return }
        starting = true
        stopRequested = false
        controller.startPictureInPicture()
    }

    func stop() {
        guard let controller, starting || active || controller.isPictureInPictureActive else { return }
        stopRequested = true
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
    }

    private func finished(_ controller: AVPictureInPictureController) {
        guard self.controller === controller else { return }
        starting = false
        stopRequested = false
        active = false
        if let pendingLayer { attach(to: pendingLayer) }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            guard self.controller === controller else { return }
            starting = true
            active = true
        }
    }
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            guard self.controller === controller else { return }
            starting = false
            if stopRequested { controller.stopPictureInPicture() }
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in finished(controller) }
    }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in finished(controller) }
    }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler complete: @escaping (Bool) -> Void) {
        Task { @MainActor in
            guard self.controller === controller, !stopRequested else { complete(false); return }
            complete(onRestore?() == true)
        }
    }
}

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private weak var compatibilityView: UIView?

    func showCompatibility(_ surface: UIView?) {
        guard compatibilityView !== surface || (surface != nil && surface?.superview !== self) else { return }
        if compatibilityView?.superview === self { compatibilityView?.removeFromSuperview() }
        compatibilityView = surface
        if let surface {
            surface.frame = bounds
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(surface)
        }
    }
}

@MainActor
private struct VideoSurface: UIViewRepresentable {
    let playback: Playback
    let compatibilitySurface: UIView?
    let videoFill: Bool
    let pictureInPicture: VideoPictureInPicture
    let locked: Bool
    let fullscreen: Bool
    let tap: () -> Void
    let jump: (Int) -> Void
    let hover: () -> Void
    let pinch: (Bool) -> Void
    let verticalDrag: (Bool, CGFloat) -> Void

    func makeCoordinator() -> Input { Input(self) }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.videoLayer.player = playback.player
        view.videoLayer.videoGravity = videoFill ? .resizeAspectFill : .resizeAspect
        pictureInPicture.attach(to: view.videoLayer)
        let input = context.coordinator
        let press = UILongPressGestureRecognizer(target: input, action: #selector(Input.press(_:)))
        press.minimumPressDuration = 0.32
        press.allowableMovement = 14
        let touch = UITapGestureRecognizer(target: input, action: #selector(Input.tap))
        touch.require(toFail: press)
        let double = UITapGestureRecognizer(target: input, action: #selector(Input.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        double.delegate = input
        double.require(toFail: press)
        touch.require(toFail: double)
        let pinchGesture = UIPinchGestureRecognizer(target: input, action: #selector(Input.pinch(_:)))
        let panGesture = UIPanGestureRecognizer(target: input, action: #selector(Input.pan(_:)))
        panGesture.delegate = input
        view.addGestureRecognizer(press)
        view.addGestureRecognizer(touch)
        view.addGestureRecognizer(double)
        view.addGestureRecognizer(pinchGesture)
        view.addGestureRecognizer(panGesture)
        view.addGestureRecognizer(UIHoverGestureRecognizer(target: input, action: #selector(Input.hover(_:))))
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        context.coordinator.surface = self
        let gravity: AVLayerVideoGravity = videoFill ? .resizeAspectFill : .resizeAspect
        if view.videoLayer.videoGravity != gravity { view.videoLayer.videoGravity = gravity }
        view.showCompatibility(compatibilitySurface)
    }

    @MainActor final class Input: NSObject, UIGestureRecognizerDelegate {
        var surface: VideoSurface
        private var dragStart: CGFloat = 0.5
        private var dragLeft = true

        init(_ surface: VideoSurface) { self.surface = surface }
        @objc func tap() { surface.tap() }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if surface.locked { return false }
            guard let view = gesture.view, view.bounds.width > 0 else { return false }
            if gesture is UITapGestureRecognizer {
                let fraction = touch.location(in: view).x / view.bounds.width
                return fraction < 0.4 || fraction > 0.6
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer, let view = pan.view else { return true }
            // Inline, vertical drags scroll the page; brightness and volume drags are fullscreen only.
            if surface.locked || !surface.fullscreen { return false }
            let v = pan.velocity(in: view)
            return abs(v.y) > abs(v.x) * 1.4
        }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard !surface.locked, let view = gesture.view else { return }
            surface.jump(gesture.location(in: view).x < view.bounds.midX ? -10 : 10)
        }

        @objc func hover(_ gesture: UIHoverGestureRecognizer) {
            if gesture.state == .began || gesture.state == .changed { surface.hover() }
        }

        @objc func press(_ gesture: UILongPressGestureRecognizer) {
            guard !surface.locked else { return }
            switch gesture.state {
            case .began:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                surface.playback.startBoost()
            case .ended, .cancelled, .failed:
                surface.playback.endBoost()
            default: break
            }
        }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard !surface.locked, gesture.state == .ended else { return }
            if gesture.scale > 1.08 { surface.pinch(true) }
            else if gesture.scale < 0.92 { surface.pinch(false) }
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard !surface.locked, let view = gesture.view, view.bounds.height > 0 else { return }
            if gesture.state == .began {
                dragLeft = gesture.location(in: view).x < view.bounds.midX
                if dragLeft {
                    dragStart = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.brightness ?? 0.5
                } else {
                    dragStart = CGFloat(min(1, surface.playback.filmVolume))
                }
            } else if gesture.state == .changed {
                let delta = -gesture.translation(in: view).y / (view.bounds.height * 0.65)
                surface.verticalDrag(dragLeft, dragStart + delta)
            }
        }
    }
}
