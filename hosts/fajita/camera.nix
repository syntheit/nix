# Camera bring-up (Tier 0/1) — the plan lives in CAMERA_PLAN.md.
#
# Phase 0: diagnostics — CLI tools, device-node access, and a survey script
# that dumps the camera stack's ground truth (media graph, sensor controls,
# VCM range, LED flash nodes) for the evidence trail in
# ~/fajita-notes/camera-tests/.
#
# Phase 1: soft-ISP tuning files. pmOS's black-level YAMLs for IMX371/IMX376
# (vendored from pmaports temp/libcamera, see camera/tuning/) fix the known
# libcamera bug where untuned sensors render all-black with purple/red
# flashes, and give the rear sensor an interim CCM (borrowed from s5kjn1 —
# replaced by a fajita-derived matrix in Phase 4). The patched libcamera is
# injected via SCOPED overrides (pipewire + wireplumber only), NOT a global
# overlay — a global overlay would rebuild gnome-shell and most of the
# desktop under emulation for no benefit.
#
# Later phases extend this module: AF patches into the same libcamera-fajita
# derivation (Phase 3), Megapixels + oneplus,fajita.conf + flash (Phase 5),
# and the phone side of the harbor darkroom pipeline (Phase 6).
{ pkgs, ... }:
let
  # libcamera + per-sensor tuning for the simple/soft IPA. The soft IPA looks
  # up <sensor-name>.yaml in <prefix>/share/libcamera/ipa/simple/ — without a
  # file it falls back to uncalibrated.yaml (no black level → the all-black
  # bug on these sensors).
  libcamera-fajita = pkgs.libcamera.overrideAttrs (old: {
    # libtiff enables cam's DNG writer — raw Bayer capture for CCM
    # calibration (Phase 4) and darkroom bursts (Phase 6):
    #   cam --camera <rear-id> --stream role=raw --file=x.dng
    # (Megapixels was dropped as the raw vehicle — see note at packages.)
    #
    # libGL (libglvnd) unlocks the soft-ISP GPU DEBAYER (DebayerEGL) so the
    # whole debayer + AWB gains + CCM + gamma run on the Adreno 630 via
    # freedreno/mesa instead of the single-threaded SDM845 CPU. This is what
    # makes the color-correction matrix affordable again: the CPU CCM path
    # (imx376.yaml STATUS block) cost ~3x the flat-LUT path and dropped the
    # ~5 MP full-res viewfinder to ~5 fps, breaking autofocus, so the CCM was
    # re-parked 2026-08-15. On the GPU the CCM is essentially free.
    #
    # WHY libGL specifically: libcamera 0.7.0's meson gates the GPU debayer on
    # `mesa_works = cc.check_header('EGL/egl.h')` (src/libcamera/meson.build)
    # and pulls `dependency('egl')` + `dependency('glesv2')`; when both the
    # header is found and softisp is enabled it sets HAVE_DEBAYER_EGL=1 and
    # compiles egl.cpp + software_isp/debayer_egl.cpp. libglvnd's dev output
    # provides egl.pc, glesv2.pc AND the EGL/GLES2 headers (incl.
    # EGL_PLATFORM_SURFACELESS_MESA + eglGetPlatformDisplay), covering the
    # gate and both pkg-config lookups in one input. libdrm (drm_fourcc.h,
    # used by egl.cpp) is already in nixpkgs' libcamera buildInputs; the
    # dma-buf / dma-heap kernel headers are in the standard toolchain.
    #
    # RUNTIME (source-verified, safe to ship): the GPU path opens a
    # SURFACELESS pbuffer EGL context (EGL_PLATFORM_SURFACELESS_MESA,
    # EGL_PBUFFER_BIT) — no display server, no GBM, no DRM master — inside the
    # wireplumber process. There is NO automatic CPU fallback: with the GPU
    # debayer compiled in, SoftwareIsp defaults to DebayerEGL and if
    # DebayerEGL::start()'s eglInitialize fails it returns -ENODEV and the
    # stream fails to start (no silent degrade to CPU). The only safe revert is
    # flipping LIBCAMERA_SOFTISP_MODE back to "cpu" (see the pin below).
    #
    # NOTE on look parity: even BEFORE re-enabling CCM, the GPU path is not
    # bit-identical to the current CPU path. The GPU fragment shader ALWAYS runs
    # `combinedMatrix` (white-balance applied via matrix multiply) + the
    # contrast S-curve + gamma, whereas the CPU non-CCM path uses a flat AWB
    # gain LUT + gamma. At the default contrast=1.0, apply_contrast is an exact
    # identity (contrastExp = tan(π/4) = 1.0), so the divergence pre-CCM is
    # just matrix-applied WB gains vs LUT WB gains through gamma — numerically
    # close but not identical. Expect a slightly different tone on the GPU path;
    # do not treat a minor tone shift as a bug. The safety net is the
    # `LIBCAMERA_SOFTISP_MODE` env var, forced to "cpu" below to keep shipped
    # behavior unchanged until the owner deliberately tests the GPU path.
    buildInputs = (old.buildInputs or [ ]) ++ [
      pkgs.libtiff
      pkgs.libGL
    ];
    # Phase 3: soft-ISP autofocus + manual controls. Vendored from
    # gitlab.com/tui/libcamera branch millicam_af_6 (Vasiliy Doylov + Pavel
    # Machek; manual-focus patch is patchwork #26241, tested upstream on
    # OnePlus 6) — rebased onto the branch's pristine base so they apply to
    # vanilla 0.7.0, mcam-app hunks dropped. AF activates per-sensor via the
    # tuning YAMLs: imx376 lists `Af:` (has the lc898217xc VCM), imx371 must
    # not (fixed-focus). The CDAF auto-starts through its focus-loss
    # detector, so Snapshot needs no AfTrigger plumbing.
    patches = (old.patches or [ ]) ++ [
      ./camera/patches/01-libcamera-software_isp-Add-focus-control.patch
      ./camera/patches/02-libcamera-software_isp-Add-brightness-control.patch
      ./camera/patches/03-libcamera-software_isp-Add-AGC-disable-control.patch
      ./camera/patches/04-libcamera-software_isp-Add-manual-exposure-control.patch
      ./camera/patches/05-libcamera-software_isp-Add-autofocus.patch
      ./camera/patches/06-AF-detect-focus-loss.patch
      ./camera/patches/07-af-Less-phases-only-take-center-of-picture-for-sha.patch
      ./camera/patches/08-af-slower-focus-but-seems-to-work.patch
      ./camera/patches/09-af-reindent-to-match-rest-of-code.patch
      # OURS (candidate for upstream feedback on the AF series): the branch's
      # focus-loss check restarts the sweep on ANY single-frame ±30% sharpness
      # deviation → continuous hunting on static scenes (observed in Snapshot).
      # Retuned 2026-08-11 after "constantly moving" field report: the v1
      # debounce (drop below 50% of the latched all-time max, 10 frames)
      # still limit-cycled because a 1-2 frame noise/AGC spike became the
      # baseline wholesale. Now: slowly-tracking baseline (EMA rise 1/8,
      # decay 1/64 only above threshold), restart below 35% for 30 frames
      # (~1.5-3 s at the soft ISP's real 10-20 fps).
      ./camera/patches/10-af-debounce-focus-loss-detection.patch
      # OURS, night-violet fix step 2 (see fajita-notes/camera-project/
      # night-violet-code-analysis.md). 11 = companion clamp: once the black
      # pedestal is correctly removed (12), near-black sums get small and the
      # R/B grey-world ratios get noisy; clamp gains to the range real
      # illuminants produce on this sensor (~2300K–9500K around the measured
      # D65 point) so noise can't peg gain_B at the 4.0 cap.
      ./camera/patches/11-awb-clamp-gains-to-illuminant-range.patch
      # 12 = root fix (UPSTREAMABLE): swstats accumulated sum_ in RAW
      # bit-depth units while awb.cpp subtracts an 8-bit-unit black offset —
      # on our 10-bit sensors only ~1/4 of the pedestal was removed, and the
      # residual skews the grey-world ratios that the gamma toe amplifies
      # into violet. Dividing every sample by `div` puts sum_ in the 8-bit
      # domain, making the existing offset correct for all bit depths.
      ./camera/patches/12-swstats-normalize-sums-to-8bit.patch
      # 13 = night-violet fix step 3 (UPSTREAMABLE): the debayer LUTs applied
      # the AWB gains to the raw value INCLUDING the black pedestal, so for
      # any gain > 1 the pedestal maps above the gamma-table zero-point —
      # dark regions render violet in dim scenes (post-12 field means
      # R90/G55/B100). Subtract black before the gain so the pedestal maps
      # to the zero-point for every channel; same fold for the CCM path
      # (out = M*(in-black) + black), matching what the GPU debayer shaders
      # already do. Per-channel-black ready for the coming dark-frame BLC.
      ./camera/patches/13-debayer-subtract-black-before-gain.patch
      # 14 = OURS, CDAF sweep quality (field: "sucks at focusing at stuff up
      # close" — locks hold (see 10) but land off-peak for near subjects).
      # Root causes: sweep scored 1 frame/position back-to-back while each
      # sharpness sample was exposed 1-2 frames (~80 ms VCM settle + pipeline
      # depth) before its recorded position → peak dragged 2-4 units (~40-80
      # of 2047 VCM counts) past truth, worst where the curve is steepest
      # (macro); the refinement pass was dead code (step 2/10=0.2 failed the
      # >0.2 guard); and position 100 (VCM 2047, macro end) was never scored.
      # Now: settle 2 frames after every move before scoring, coarse 0..100
      # step 5 (21 samples incl. 100) + real fine pass (peak±5, step 1) +
      # parabolic peak interpolation (~±10 VCM counts), and the loss-detection
      # baseline seeds from a settled frame at the lock instead of the sweep
      # max. ~105 frames/sweep (5-10 s at 10-20 fps; was ~70 mis-paired).
      ./camera/patches/14-af-sweep-quality.patch
      # 15 = OURS, low-light brightness ceiling (UPSTREAMABLE). libcamera has
      # no CameraSensorHelper for imx376/imx371, so the soft IPA logged
      # "Failed to create camera sensor helper" and drove the AGC in RAW
      # V4L2 gain CODES instead of real gain multiples: analogue gain seeded
      # at the sensor's default code 0, and the AGC's multiplicative up-ramp
      # (again *= 11/10) can't move off 0 -> it crawls +1 code/frame while
      # exposure is already pinned at exposureMax, so dusk/indoor scenes
      # brighten far too slowly and never express the real gain range. Both
      # sensors are register-identical to the in-tree imx258 (Intel 2018
      # drivers, analogue gain CCI_REG16(0x0204), range 0..480 written
      # verbatim), so they take imx258's Sony/SMIA model
      # AnalogueGainLinear{ 0, 512, -1, 512 } => gain = 512/(512-code), i.e.
      # 1.0x at code 0 up to 16.0x at code 480, plus the 64-DN 10-bit
      # pedestal (blackLevel 4096, same value the tuning YAMLs already set).
      # With the helper the AGC seeds again at 1.0x and ramps real
      # multiples, so low light brightens promptly and reaches a usable
      # ceiling. Denominator 512 is the documented imx258-datasheet formula
      # for this identical register (imx376/imx371 datasheets aren't public
      # -> inferred by driver identity); verify on-device by comparing
      # requested vs achieved AnalogueGain metadata at high gain.
      ./camera/patches/15-camera-sensor-helper-imx376-imx371.patch
      # 16 = OURS, AGC ramp efficiency (UPSTREAMABLE), companion to 15. The
      # soft AGC ramps EXPOSURE to exposureMax before it engages analogue
      # gain, and exposureMax is the V4L2 EXPOSURE control max -- which the
      # driver reports for the MAXIMUM frame length (max VBLANK): 65515 lines
      # on IMX376. But the soft IPA never programs VBLANK (it only writes
      # exposure/gain/focus), so the frame length is pinned at its minimum
      # (height + vblank.min = 1080 + 2796 = 3876) for the whole session and
      # the sensor can't integrate past the frame period. So the AGC burns
      # ~30 frames ramping exposure 3876 -> 65515 (10%/frame) with zero
      # brightness gain before finally switching to gain -- low light
      # brightens far too slowly. Fix: cap exposureMax at
      # context_.sensorInfo.minFrameLength (framework-filled from
      # height + vblank.min), so the ramp hands off to analogue gain as soon
      # as real integration is maxed. Only ever LOWERS the ceiling ->
      # cannot over-expose or oscillate (AGC hysteresis untouched); guarded
      # to a no-op when frame-length info is unpopulated. With 15 (gain now
      # seeds at 1.0x and ramps real 1.0-16x multiples) this makes dusk /
      # indoor scenes brighten promptly and reach a usable ceiling.
      ./camera/patches/16-agc-cap-exposure-to-frame-length.patch
      # 17 = OURS, CDAF low-contrast robustness + window fix. The sharpness
      # metric (patch 08) accumulated the green squared-gradient only where
      # (5*x)/width==3 && (5*y)/height==3, i.e. x,y in [0.6,0.8) -- a 4% patch
      # in the LOWER-RIGHT quadrant, not the centre the comments claim. Field:
      # a ~1-2 m indoor shot of flat white surfaces (washing machine / white
      # cabinets / tiles) locked at the wrong distance and came out uniformly
      # soft -- the tiny off-centre patch saw almost no texture, so the
      # squared-gradient sum was a few noise counts, and normalising by the
      # bright field's large green sum drove the metric to near zero with high
      # variance -> the coarse-sweep argmax was noise-driven and the lens
      # landed at an arbitrary distance. Fix: sample the CENTRED middle third
      # ((3*x)/width==1 && (3*y)/height==1, x,y in [1/3,2/3)) -- re-centres on
      # where the user aims and grows 4% -> ~11% of the frame (~9x the sampled
      # pixels, ~3x metric SNR on marginal texture). Stays exactly ratiometric
      # (sharpness and its per-line sumG normaliser both scale with the
      # window; AF only compares against its own running peak), so no sweep
      # constant needs retuning. Cannot rescue a truly textureless target --
      # CDAF has no gradient to climb on a flat field regardless of window
      # size (that needs PDAF/hybrid hardware this contrast-only sensor lacks);
      # multi-zone weighting + a low-contrast hold-position guard are the
      # tuning follow-ups deliberately left out of this minimal change.
      ./camera/patches/17-swstats-af-window-center-third.patch
      # 18 = OURS, CPU-path color baseline (fajita). With the CCM re-parked
      # (imx376.yaml STATUS: the CPU CCM STORE_PIXEL path is ~3x/pixel and
      # dropped the ~5 MP viewfinder to ~5 fps, breaking AF), the shipped look
      # is a mild flat green-grey cast + low saturation. Saturation is
      # unreachable here (Adjust::applySaturation only touches combinedMatrix,
      # which the flat non-CCM debayer branch never reads) and a diagonal CCM
      # is NOT cheaper -- ccmEnabled is a compile-time template arg so the CCM
      # branch always pays the full 3x3. The one free lever is the per-channel
      # WB gains that already feed the flat LUT: a tiny post-gray-world trim
      # lifts R/B vs the pinned G=1.0 to push the neutral point off green
      # toward true grey, at zero extra per-pixel cost. Gated on !ccmEnabled
      # so it is a no-op (and cannot perturb the calibrated matrix's white
      # point) the moment the CCM/GPU path is enabled -- no double-correction.
      # A/B: set kGreenCastTrimR/B to 1.0 in the patch for identity.
      ./camera/patches/18-awb-neutralize-green-cast.patch
    ];
    postInstall = (old.postInstall or "") + ''
      install -Dm644 ${./camera/tuning/imx371.yaml} $out/share/libcamera/ipa/simple/imx371.yaml
      install -Dm644 ${./camera/tuning/imx376.yaml} $out/share/libcamera/ipa/simple/imx376.yaml
    '';
  });

  # The libcamera SPA plugin ships inside pipewire's package, and WirePlumber
  # (which hosts the camera monitor) resolves SPA plugins via ITS pipewire
  # input — both must see libcamera-fajita or the session keeps loading the
  # untuned stack.
  pipewire-fajita = pkgs.pipewire.override { libcamera = libcamera-fajita; };
  wireplumber-fajita = pkgs.wireplumber.override { pipewire = pipewire-fajita; };

  # Ground-truth dump of the camera stack. Read-only — safe to run any time.
  # Usage (from harbor): ssh fajita fajita-cam-survey > survey.log
  fajita-cam-survey = pkgs.writeShellApplication {
    name = "fajita-cam-survey";
    runtimeInputs = [
      pkgs.v4l-utils
      libcamera-fajita
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      shopt -s nullglob

      say() { printf '\n===== %s =====\n' "$1"; }
      try() {
        printf -- '\n--- $ %s\n' "$*"
        "$@" || printf -- '[exit %s]\n' "$?"
      }

      say "fajita camera survey — $(date -Is)"
      try uname -r

      say "device-tree compatible"
      tr '\0' '\n' < /proc/device-tree/compatible || true

      say "kernel log (camera subsystem)"
      try sudo sh -c 'dmesg | grep -iE "imx37|imx519|camss|lc898|cci|csiphy|vfe|venus" | tail -n 80'

      say "media topology"
      try media-ctl -d /dev/media0 -p

      say "media topology (dot — for graphviz rendering)"
      try media-ctl -d /dev/media0 --print-dot

      say "libcamera enumeration"
      try cam --list

      for idx in 1 2 3; do
        say "libcamera camera $idx"
        try cam --camera "$idx" --list-controls
        try cam --camera "$idx" --list-properties
        try cam --camera "$idx" -I
      done

      # Per-subdev: controls (the VCM's focus_absolute lives here), pad
      # formats, mbus codes, crop rectangles (Phase 7 FoV evidence).
      for sd in /dev/v4l-subdev*; do
        name=$(cat "/sys/class/video4linux/$(basename "$sd")/name" 2>/dev/null || echo '?')
        say "subdev $sd ($name)"
        try v4l2-ctl -d "$sd" --list-ctrls
        try v4l2-ctl -d "$sd" --get-subdev-fmt pad=0
        try v4l2-ctl -d "$sd" --list-subdev-mbus-codes pad=0
        try v4l2-ctl -d "$sd" --get-subdev-selection pad=0,target=crop
      done

      for v in /dev/video*; do
        name=$(cat "/sys/class/video4linux/$(basename "$v")/name" 2>/dev/null || echo '?')
        say "video node $v ($name)"
        try v4l2-ctl -d "$v" --list-formats-ext
      done

      say "LED flash hardware (Phase 5b FlashPath target)"
      try command ls -l /sys/class/leds/
      for led in /sys/class/leds/*flash* /sys/class/leds/*torch*; do
        say "led $led"
        try command ls "$led"
        try cat "$led/max_brightness"
      done

      say "i2c camera/VCM devices"
      grep -H . /sys/bus/i2c/devices/*/name 2>/dev/null | grep -iE 'imx|lc898' || true

      say "identity"
      try id
    '';
  };
in
{
  # Snapshot fork (the "Snapshot-centric" plan): overlay the stock snapshot
  # with our patch — nothing else depends on snapshot, so this rebuilds one
  # leaf package. Features (patch 20, applies to the in-tree Aperture too —
  # vendored deps, so no cargo-hash pain):
  #  1. Full-res capture: Aperture's MAX_HEIGHT 1080 -> 1944 so the rear
  #     IMX376 negotiates its native 2592x1940 instead of 1080p.
  #  2. LED flash: rear photos strobe the pmi8998 white:flash via sysfs
  #     when the `flash-enabled` gsettings key is on (default off; toggle:
  #     gsettings set org.gnome.World.Snapshot flash-enabled true — check
  #     schema id with `gsettings list-schemas | grep -i snapshot`).
  #  3. Warm screen flash: front photos paint the panel warm-white for
  #     ~1.4s (FlashBin gains a warm mode); the capture happens mid-hold.
  #  4. WYSIWYG capture: take_picture saves the viewfinder's own last
  #     frame (fakesink branch on the tee + convert_sample_async) instead
  #     of going through camerabin's capture path — camerabin renegotiates
  #     the source per capture, restarting libcamera and resetting the
  #     soft-ISP's AWB/AF, which made photos violet/defocused even when
  #     the viewfinder looked perfect. Photo == viewfinder by construction.
  #  5. Upright pixels: the capture path rotates the frame per the
  #     pipeline's sticky image-orientation tag (rear rotate-90, front
  #     rotate-270) via videoflip before JPEG encode. camerabin only wrote
  #     EXIF orientation (which many viewers ignore); v4 briefly lost even
  #     that by bypassing camerabin's tagsetter.
  nixpkgs.overlays = [
    (_final: prev: {
      snapshot = prev.snapshot.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./camera/patches/20-snapshot-flash-and-fullres.patch
        ];
      });
    })
  ];

  environment.systemPackages = [
    pkgs.v4l-utils # v4l2-ctl + media-ctl — subdev controls / media-graph poking
    libcamera-fajita # `cam` CLI — enumeration + capture through the (tuned) soft ISP
    fajita-cam-survey
    # Phase 2: fajita-focus — manual/auto focus via the lc898217xc VCM
    # (contrast hill-climb over `cam` captures; see packages/fajita-camera-tools)
    (pkgs.callPackage ../../packages/fajita-camera-tools { })
    # Read-only GPU-debayer feasibility probe: surfaceless EGL + dma-buf import check for the Adreno 630; safe to run on-device (does not touch the camera pipeline).
    (pkgs.callPackage ../../packages/fajita-egl-probe { })
    # Megapixels: DROPPED as a user-facing app (2026-07-17, Daniel's call,
    # verified on-device) — it bypasses the entire tuned+AF libcamera path
    # (raw V4L2: no black level, no AWB, no AF, crude preview debayer) and
    # its UI is desktop-shaped. Its only unique value was DNG capture, now
    # covered by `cam --stream role=raw --file=x.dng` (libtiff above).
    # The bring-up artifacts stay: 3 upstreamable patches in
    # camera/patches/, device config in camera/megapixels/, derivations in
    # git history (bd832f5). Flash/full-res land in a Snapshot fork instead.
  ];

  # Camera path only — audio/BT config for pipewire lives in default.nix and
  # is unaffected (same pipewire source, just built with our libcamera).
  services.pipewire.package = pipewire-fajita;
  services.pipewire.wireplumber.package = wireplumber-fajita;

  # SAFETY PIN for the newly-compiled GPU debayer (see the libGL note on
  # libcamera-fajita above). With HAVE_DEBAYER_EGL compiled in, libcamera's
  # SoftwareIsp now DEFAULTS to the GPU DebayerEGL and has NO automatic
  # runtime fallback to the CPU debayer — if the surfaceless EGL context
  # can't init, DebayerEGL::start() returns -ENODEV and the camera stream
  # fails to start outright (source: software_isp.cpp selects DebayerEGL when
  # LIBCAMERA_SOFTISP_MODE is unset or "gpu"; simple.cpp aborts start on the
  # error, no CPU retry). Pinning to "cpu" keeps the shipped behavior as-is
  # (single-threaded CPU debayer, CCM still parked). The GPU look will differ
  # slightly even pre-CCM — see the NOTE on look parity in the libGL comment
  # above. wireplumber hosts the libcamera SPA camera monitor node, so the env
  # must be set on ITS user service.
  #
  # CAVEAT: this pin works because fajita runs pipewire/wireplumber as USER
  # services. If `services.pipewire.systemWide` were ever set true, wireplumber
  # would become a system unit and this `systemd.user.services.wireplumber
  # .environment` line would silently stop applying — revisit the pin location
  # if that ever changes.
  #
  # TO TEST the GPU path on-device:
  #   1. Flip this to "gpu" (or remove the line entirely), rebuild + deploy.
  #   2. Sanity-check the EGL stack before trusting results: verify
  #      /run/opengl-driver/lib exists with a mesa 50_mesa.json ICD, and run
  #      a surfaceless EGL probe — it should report the Adreno 630 / freedreno
  #      renderer, not a zink or kms_swrast software fallback (those would
  #      eglInitialize-succeed but defeat the purpose).
  #   3. To re-enable CCM at the same time, follow the "TO RE-ENABLE" recipe
  #      in imx376.yaml's STATUS block — the `- Ccm:` entry MUST stay between
  #      `Awb` and `Adjust` in the algorithm list (Awb must precede Ccm so the
  #      debayer's `combinedMatrix = ccm * gainMatrix`; patch 13's
  #      black-subtraction fold assumes exactly this order). Re-enabling CCM
  #      also flips `ccmEnabled=true`, which re-activates Adjust's saturation
  #      path — see the STATUS block for the full ordering rationale.
  systemd.user.services.wireplumber.environment.LIBCAMERA_SOFTISP_MODE = "cpu";

  # Camera device nodes. systemd's default 70-uaccess rules already tag
  # video4linux devices for the active seat; make it explicit and cover the
  # /dev/media* controller nodes too, so both the seat user (Snapshot via
  # pipewire) and ssh sessions (video group) can open the full media graph.
  services.udev.extraRules = ''
    SUBSYSTEM=="video4linux", GROUP="video", MODE="0660", TAG+="uaccess"
    SUBSYSTEM=="media", GROUP="video", MODE="0660", TAG+="uaccess"

    # Phase 5b: pmi8998 flash LED — Megapixels strobes it by writing 1 to
    # flash_strobe, which is root-only sysfs by default. Group-write for
    # video. (The torch QS toggle uses logind SetBrightness — unaffected.)
    ACTION=="add", SUBSYSTEM=="leds", KERNEL=="white:flash", \
      RUN+="${pkgs.runtimeShell} -c 'chgrp video /sys%p/flash_strobe /sys%p/flash_brightness /sys%p/brightness; chmod 664 /sys%p/flash_strobe /sys%p/flash_brightness /sys%p/brightness'"
  '';
}
