import Foundation

struct ContextDecision: Identifiable {
    enum Goal: String { case pause, wait, privacy, room, hand, observe }

    let goal: Goal
    let title: String
    let reason: String
    let limit: String

    var id: Goal { goal }
    var icon: String {
        switch goal {
        case .pause: "pause.circle"
        case .wait: "hourglass"
        case .privacy: "eye.slash"
        case .room: "figure.arms.open"
        case .hand: "hand.raised"
        case .observe: "waveform"
        }
    }

    init(_ goal: Goal, _ title: String, _ reason: String, _ limit: String) {
        self.goal = goal
        self.title = title
        self.reason = reason
        self.limit = limit
    }
}

/// Computes an advisory snapshot with no access to the router or device adapters.
enum ContextReasoner {
    static func shouldCover(_ state: WorldState) -> Bool {
        guard state.privateWork, state.officeMapped, state.desk == .occupied,
              !state.shielded, !state.stopped, !state.replay,
              case .approaching(let seconds, true) = state.approach else { return false }
        return seconds > 0 && seconds <= 2
    }

    static func evaluate(_ state: WorldState) -> ContextDecision {
        if state.shielded {
            return ContextDecision(.pause, "Shield active", "The screen is covered.",
                                   "Only the existing owner verification flow can restore it.")
        }
        if state.stopped || state.replay {
            return ContextDecision(.pause, state.stopped ? "Automation stopped" : "Replay · advice paused",
                                   "Live recommendations are suspended.", "Replay cannot authorize a live action.")
        }
        switch state.desk {
        case .unknown:
            return ContextDecision(.wait, "Waiting for desk camera", "No fresh desk frame is available.",
                                   "Office motion alone cannot establish who is at the desk.")
        case .absent:
            return ContextDecision(.wait, "Operator out of view", "The desk camera does not see the operator.",
                                   "Walk-away protection runs independently.")
        case .multiple:
            return ContextDecision(.privacy, state.privateWork ? "Cover private work" : "Check screen privacy",
                                   "Multiple faces are visible. Privacy takes priority over hand and room cues.",
                                   "Face count does not establish identity or viewing direction.")
        case .occupied: break
        }

        let roomSignal: Bool
        switch state.pose {
        case .holding, .triggered: roomSignal = true
        default: roomSignal = false
        }
        if let motion = state.approach {
            let urgent: Bool
            switch motion {
            case .approaching(let seconds, let continuing): urgent = continuing || seconds <= 1
            case .reached: urgent = true
            case .noLongerProjected: urgent = false
            }
            if urgent && state.privateWork {
                return ContextDecision(.privacy, "Consider covering private work",
                                       "You marked this session private. " + motion.title + ". " +
                                       "Privacy takes priority over interaction cues.",
                                       "The track could be you. Screen contents and gaze are unknown.")
            }
            if case .approaching = motion {
                return ContextDecision(.observe, motion.title, motion.explanation,
                                       "A person can stop or turn. Screen contents and gaze are unknown.")
            }
        }

        switch state.pose {
        case .rejectedAmbiguousGroup, .rejectedCropped:
            return ContextDecision(.wait, "Room signal unclear", "The pose is cropped or more than one person is visible.",
                                   "A single complete pose is needed to interpret the signal.")
        default: break
        }
        if roomSignal {
            if !state.armed || state.handActive {
                return ContextDecision(.wait, state.armed ? "Conflicting hand and room cues" : "Room control unarmed",
                                       state.armed ? "Both input modes are active." : "A raised arm alone is insufficient.",
                                       "Intent is uncertain. The room controller enforces arming independently.")
            }
            return ContextDecision(.room, "Room signal · armed", "The arm pose coincides with an armed room preset.",
                                   "Only the room controller can confirm a completed hold.")
        }
        if let motion = state.approach {
            return ContextDecision(.observe, motion.title, motion.explanation,
                                   "This describes one anonymous path. Other people may be out of view.")
        }
        return ContextDecision(state.handActive ? .hand : .observe,
                               state.handActive ? "Hand control active" : "Operator in view",
                               state.handActive ? "A recent hand input is present without a competing room signal." :
                                   "The desk camera sees the operator. No higher priority cue is active.",
                               state.officeMapped ? "No current desk prediction. Coverage may be incomplete." :
                                   "Office motion is unavailable without an active mapped feed.")
    }
}
