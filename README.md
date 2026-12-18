<p align="center">
  <img src="docs/assets/icon.png" width="104" alt="Moonlid crescent">
</p>
<h1 align="center">Moonlid</h1>
<p align="center"><strong>Control your Mac’s AI agent from your iPhone.</strong></p>
<p align="center">Watch your desktop over Wi-Fi or USB. Talk to Skydive through your AirPods or take over with touch and the keyboard.</p>
<p align="center">
  <a href="#install-with-your-coding-agent">Install</a> ·
  <a href="#getting-started">Get started</a> ·
  <a href="#voice">Voice</a> ·
  <a href="#closed-lid">Closed lid</a> ·
  <a href="PRIVACY.md">Privacy</a>
</p>

## Install with your coding agent

Moonlid is a source-only alpha. You’ll need a Mac (macOS 14+), an iPhone (iOS 16.4+), a USB cable, Xcode 27.1 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple account signed in to Xcode.

Paste this into Claude Code, Codex, or your coding agent on the Mac.

```text
Install Moonlid on this Mac. Clone the main branch of
https://github.com/DaniyalMughal1/moonlid with --depth 1 into a new
folder under ~/Developer.
Review scripts/install.sh, run it with --check, and explain any missing tools.
Build and launch the Mac app, then help me sign and install the iPhone app.
Guide me through Developer Mode, permissions, and pairing one step at a time.
Let me handle sign-in and approvals. Ask before installing extra software or
changing system settings. Help me control the desktop and set up my agent.
```

A free Xcode Personal Team works. Run `scripts/install.sh --iphone` from the same folder every seven days to renew the iPhone app.

<a name="install-by-hand"></a>
<details>
<summary><strong>Install by hand</strong></summary>

1. Open Xcode once and add your Apple account. In Terminal, run the following commands.

   ```sh
   git clone --depth 1 https://github.com/DaniyalMughal1/moonlid.git ~/Developer/moonlid
   cd ~/Developer/moonlid
   scripts/install.sh --check
   scripts/install.sh --mac
   ```

2. Connect your unlocked iPhone by cable, tap **Trust**, and pair it in Xcode.
3. On the iPhone, open **Settings → Privacy & Security → Developer Mode**. Turn it on, restart, and confirm.
4. Run `scripts/install.sh --iphone` with the phone unlocked. If prompted, trust your developer profile under **Settings → General → VPN & Device Management**.

</details>

## Getting started

1. Open Moonlid on both devices. Allow screen recording on the Mac and local network access on the iPhone. Pair only if the codes match.
2. Choose **Mirror** to see your Mac desktop. To interact, grant Moonlid Accessibility access on the Mac, allow input for this phone, then tap **Control** on the iPhone.
3. Open the agent tray. **Manual Desktop** gives you direct control. Choose **Skydive** if you have it enabled in ChatGPT on your Mac. With [Freefall](SKYDIVE_SETUP.md#agents) and Ollama, a local model previews actions without executing them.

## Camera Trackpad Test (experimental)

On an iPhone with a front TrueDepth camera, open **Settings & Help → Input → Camera Trackpad Test**. This local test works without pairing, saves no images and sends no pointer actions.

Tap **Start Camera**. Keep your index or middle finger and a patch of level desk in the frame. Green dots mark the detected desk. The app finds it automatically and follows changes in phone angle. If the camera cannot see the area near the base, slide your hand farther away or rotate the phone into landscape.

| View | What it shows |
| --- | --- |
| **Video** | The front camera with fingertip markers |
| **Depth** | TrueDepth distances from the lens. Amber is near, teal is intermediate, indigo is far and black indicates missing or out-of-range readings. |
| **Overlay** | The depth colors over the video |
| **Both** | Video and depth in separate panes |

**Gap** estimates the distance between the finger pad and the desk. The app uses the depth map, phone tilt and an estimate of fingertip thickness. Vision locates each fingertip. Contact detection needs reliable depth on both the finger and the desk. Finger shape, occlusion and depth noise can affect the result, especially for very low hovers.

Once the phone settles, a smaller patch of visible desk can keep tracking active. New hits require fresh desk readings. The test hides the middle marker when the finger appears folded back toward the palm or both markers appear on the same fingertip. Brief tracking gaps keep the last status visible. Longer gaps show **Unknown**.

A hit counts when a finger changes from hover to touch. To check accuracy at different phone angles, repeat these steps.

1. Slide your fingers along the desk, then lift them. Tap **Clear Hits** and hover for ten seconds. Both counts should stay at zero.
2. Tap ten times with your index finger while keeping the middle finger curled. Check that only the index count increases. Then try ten middle taps and ten simultaneous taps.
3. Cover part of the desk and check that the remaining green dots stay on the surface as you tap.

## Voice

For Skydive, connect your AirPods to the iPhone. Install [BlackHole 2ch](https://existential.audio/blackhole/) on your Mac and select it as the microphone for Skydive.

- **Mac** — In Moonlid → Settings → System → **Live Speech from iPhone**, choose BlackHole and play the test phrase. Once Skydive hears it, confirm and allow live speech from your phone.
- **iPhone** — In the tray settings, select your AirPods under **Microphone → Input**. Hold **Talk** to speak and release to mute. To interrupt a task, tap **Stop on Screen**, then tap Skydive’s **Stop** button.

## Closed lid

Keep the MacBook plugged in on a hard, ventilated surface. Start **Availability** in Moonlid’s System settings. Choose **Extend**, move your windows to the iPhone display, and confirm you can see them before closing the lid.

> **Experimental.** Under **Settings → System → Availability**, enabling **Stay Awake with Lid Closed** changes sleep for the entire Mac. It can stay on after Moonlid quits or crashes. Never put the MacBook in a bag while it’s running.

## Recovery

Choose **Turn Sleep Back On** under **Availability** when you finish. Ending the timer alone leaves the system setting unchanged. See the [recovery guide](SKYDIVE_SETUP.md#6-recovery) for screen and microphone issues.

To uninstall, restore sleep first, run `scripts/install.sh --uninstall` on the Mac, and remove the iPhone app.

[Privacy](PRIVACY.md) · [Security](SECURITY.md) · [Get help](SUPPORT.md)

## Credits and license

Moonlid is an independent [GPL-3.0](LICENSE) fork of [MeowDisplay](https://github.com/raiseCatError/meowdisplay) v2.2.0, built on [OpenDisplay](https://github.com/peetzweg/opendisplay) by Philip Poloczek. We adapted the streaming and remote input code in December 2026 and added agent controls and voice routing. See [third-party notices](THIRD_PARTY_NOTICES.md) for attribution and changes.

Moonlid is independent of OpenAI and Apple and comes without warranty.
