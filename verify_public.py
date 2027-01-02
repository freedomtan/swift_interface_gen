#!/usr/bin/env python3
"""
verify_public.py — Use public SDK frameworks as groundtruth to verify swift-interface-gen.

For each public framework that has both a .tbd and a .swiftinterface, this script:
  1. Runs swift-interface-gen on the .tbd to produce a GeneratedInterface.swift
  2. Compiles a first-pass dylib (no exports list) and counts missing symbols
  3. Runs the full pipeline (stubs + exports list) and counts final missing symbols
  4. Parses Apple's real .swiftinterface and our generated interface
  5. Computes declaration coverage (type + member match ratios)
  6. Writes results to public_fw_results.json and prints a summary table

Usage:
  python3 verify_public.py [--frameworks F1,F2,...] [--baseline] [--jobs N] [--keep-temp]

  --frameworks   Comma-separated list of framework names to test (default: curated subset)
  --baseline     Write results to public_fw_baseline.json for future regression comparison
  --jobs N       Parallel workers (default: 4)
  --all          Test all 196 frameworks (slow)
  --keep-temp    Preserve temporary build directory after completion (default: clean up)
"""

import os
import sys
import re
import json
import shutil
import argparse
import subprocess
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

# Reused to build a missing private-target dependency (e.g. FeatureFlags, CoreAICompiler) on
# demand -- see emit_empty_stub()'s project_fw fallback below. orchestrate.py's own paths are
# relative to the process cwd, same assumption SCRIPT_DIR-based code here already makes.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import orchestrate

# Guards concurrent ThreadPoolExecutor workers from racing to build the same private-target
# dependency into the shared repo-root LocalFrameworks/ at the same time.
_dep_build_lock = threading.Lock()

_TBD_TYPE_KINDS_CACHE = {}
_TBD_TYPE_KINDS_LOCK = threading.Lock()
_TBD_DESCRIPTOR_RE = re.compile(r'_\$s[A-Za-z0-9_]+(?:CMn|OMn|VMn|Mp)\b')


def _resolve_dependency_type_kinds(mod_name):
    """Resolve ABI nominal/protocol type kinds from mod_name's SDK .tbd (cached)."""
    with _TBD_TYPE_KINDS_LOCK:
        if mod_name in _TBD_TYPE_KINDS_CACHE:
            return _TBD_TYPE_KINDS_CACHE[mod_name]

    candidates = [
        os.path.join(SDK_ROOT, "System", "Library", "PrivateFrameworks", f"{mod_name}.framework", f"{mod_name}.tbd"),
        os.path.join(SDK_ROOT, "System", "Library", "Frameworks", f"{mod_name}.framework", f"{mod_name}.tbd"),
        os.path.join(SDK_ROOT, "System", "Library", "SubFrameworks", f"{mod_name}.framework", f"{mod_name}.tbd"),
    ]
    tbd_path = next((p for p in candidates if os.path.exists(p)), None)
    kinds = {}
    if tbd_path:
        try:
            with open(tbd_path, errors="ignore") as f:
                tbd_text = f.read()
            syms = sorted(set(_TBD_DESCRIPTOR_RE.findall(tbd_text)))
            if syms:
                proc = subprocess.run(
                    ["swift", "demangle", "--compact"],
                    input="\n".join(syms),
                    text=True,
                    capture_output=True,
                )
                dem_lines = proc.stdout.splitlines()
                prefix = f"{mod_name}."
                for sym, dem in zip(syms, dem_lines):
                    if sym.endswith("CMn"):
                        kind = "class"
                    elif sym.endswith("OMn"):
                        kind = "enum"
                    elif sym.endswith("VMn"):
                        kind = "struct"
                    elif sym.endswith("Mp"):
                        kind = "protocol"
                    else:
                        continue
                    cleaned = dem
                    if cleaned.startswith("nominal type descriptor for "):
                        cleaned = cleaned[len("nominal type descriptor for "):]
                    elif cleaned.startswith("protocol descriptor for "):
                        cleaned = cleaned[len("protocol descriptor for "):]
                    if not cleaned.startswith(prefix):
                        continue
                    rel_path = cleaned[len(prefix):]
                    if not rel_path or any(ch in rel_path for ch in " ()<>"):
                        continue
                    kinds[rel_path] = kind
        except OSError:
            pass

    with _TBD_TYPE_KINDS_LOCK:
        _TBD_TYPE_KINDS_CACHE[mod_name] = kinds
    return kinds

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

SDK_ROOT = subprocess.check_output(["xcrun", "--show-sdk-path"]).decode().strip()
FRAMEWORKS_DIR = f"{SDK_ROOT}/System/Library/Frameworks"
SCRIPT_DIR = Path(__file__).resolve().parent

# Curated subset: pure-Swift, well-bounded, representative variety
CURATED = [
    "Combine",
    "Network",
    "MetricKit",
    "CoreML",
    "TabularData",
    "Charts",
    "SwiftData",
    "StoreKit",
    "CreateML",
    "Translation",
    "CryptoKit",
    "TipKit",
    "HealthKit",
    "GameKit",
    "SoundAnalysis",
    "Speech",
    "Vision",
    "NearbyInteraction",
    "MetalPerformanceShadersGraph",
    # Added after a full --all sweep confirmed these 38 already PASS (0 missing symbols)
    # against the current SDK -- expanding curated coverage at zero code-change risk.
    "AVKit",
    "AccessoryAccess",
    "AutomaticAssessmentConfiguration",
    "BrowserEngineCore",
    "CarKey",
    "ClassKitUI",
    "CoreMotion",
    "CoreSpotlight",
    "CoreTelephony",
    "CoreText",
    "CrashReportExtension",
    "CryptoTokenKit",
    "DeclaredAgeRange",
    "DeviceDiscoveryExtension",
    "ExternalAccessory",
    "FSKit",
    "GameSave",
    "GeoToolbox",
    "LinkSecurity",
    "LiveCommunicationKit",
    "LocalAuthentication",
    "LocalAuthenticationEmbeddedUI",
    "MediaAccessibility",
    "MediaIntents",
    "PermissionKit",
    "Photos",
    "ScreenCaptureKit",
    "SharedWithYouCore",
    "StateReporting",
    "Symbols",
    "VisionKit",
    "_ARKit_SwiftUI",
    "_NowPlaying_AppIntents",
    "_QuickLook_SwiftUI",
    "_ScreenCaptureKit_SwiftUI",
    "_SpatialPreview_SwiftUI",
    "_WorkoutKit_SwiftUI",
    "iTunesLibrary",
    # Added after fixing docs/verify_public-history.md's bucket 5 (renamed types) --
    # extending the existing ObjC-rename tables (Sec*Ref/CG*Ref/NSURL*/NSFileHandle) fixed these
    # 4 outright.
    "IdentityDocumentServices",
    "LightweightCodeRequirements",
    "ManagedApp",
    "Virtualization",
    # Added after fixing bucket 9 (attribute placement -- __owned/nonisolated(nonsending)
    # leaking into escapeClosures' rendered closure-type attrs).
    "SpatialPreview",
    # Added after fixing bucket 7 (simplifyType collapsing a method/init/closure parameter
    # list to a bare unparenthesized type, e.g. "initAny throws").
    "NowPlaying",
    # Added after extending knownAPIFragments (bucket 1b): cross-framework imports for
    # AVPlayer, SCNScene, SKScene, AudioComponentDescription → AVFoundation, SceneKit,
    # SpriteKit, AudioToolbox.
    "_AVKit_SwiftUI",
    "_SceneKit_SwiftUI",
    "_SpriteKit_SwiftUI",
    "AudioAccessoryKit",
    # Added after extending knownAPIFragments with NSImage→AppKit and INIntent→Intents
    # (the "forward-declared ObjC class" bucket).
    "MediaPlayer",
    "_Intents_TipKit",
    # Added after aliasing a framework's own undeclared ObjC/C types (ColorSyncProfileRef,
    # NEProviderStopReason, ...) to their local __C_ stub: bare-name alias limited to names
    # carrying the framework's own prefix and not already declared by the ObjC bridge header.
    "ColorSync",
    "NetworkExtension",
    # Added after stubbing types that carry the owning framework's prefix, are declared nowhere in
    # that framework, and are imported via ClangImporter ("__C.<Name>" in a demangled symbol):
    # DiskImageKit's DIImageHandle, LocalAuthentication's LAAuthenticator (seen by the overlay).
    "DiskImageKit",
    "_LocalAuthentication_SwiftUI",
    # Already passing before this suite grew, with real symbols to check (23 TBD symbols, 0
    # first-pass stubs). Five other already-passing overlays are left out on purpose: they export 0
    # TBD symbols, so they pass vacuously and would only inflate the count.
    "_AppIntents_HealthKit",
    "_MediaPlayer_AppIntents",
    # Added after extending knownAPIFragments (AudioToolbox/Matter/Spatial/ModelIO/PassKit/
    # AVFoundation/etc.), adding Spatial to SYSTEM_MODULES, and adding CMFormatDescriptionRef/
    # Spatial/AVCaptureDevice ObjC-to-Swift renames.
    "CoreAudioKit",
    "DockKit",
    "ImmersiveMediaSupport",
    "MatterSupport",
    "_PassKit_SwiftUI",
    # Added after Tier 1 #2 fixes (IOKit.hid + actor nonisolated stdlib witnesses,
    # comment/dotted-name/NSNotificationName stub-scan fixes, Swift.Result + pack
    # expansion, externalTypeGenericInfo param names/bounds, and Translation shadow).
    "CoreHID",
    "MediaExtension",
    "MediaIntelligence",
    "_FoundationModels_AppKit",
    "_PermissionKit_SwiftUI",
    "_SwiftData_SwiftUI",
    "_Translation_SwiftUI",
    # Added after Option 1 quick-win fixes (NSDimension/CFDictionaryRef/CFAllocatorRef renames,
    # non-primitive enum raw types, __C nested generic path resolution, header-based self-owned
    # stub detection, excluding own types from selfGuardedFragments, NSManagedObject/NSObject init
    # overrides).
    "AudioToolbox",
    "CoreData",
    "DataDetection",
    "FileProvider",
    "IdentityLookup",
    "ShazamKit",
    "VideoSubscriberAccount",
    "VideoToolbox",
    "WorkoutKit",
    # Added after Batch 4 fixes (AttributedStringKey Value inference + fallback typealias
    # deduplication, Transferable/BrowserProvider/unconstrained associatedtype synthesis,
    # header typedef macro annotations, ObjC-class prefixes, unresolvable private Clang
    # type aliases, ObjectiveCBridgeable SPI exclusion, and ObjC/Swift renames).
    "Accessibility",
    "Cinematic",
    "EventKit",
    "GameController",
    "LinkPresentation",
    "QuickLookThumbnailing",
    "SecurityUI",
    "SharedWithYou",
    "WiFiAware",
    # Added after Batch 5 fixes (referenced-type stubbing in emit_empty_stub,
    # NSURLSessionAuthChallengeDisposition/NSURLCredential renames, Transferable on classes,
    # public-SDK SPI type resolution/stubbing via hasPublicSDKInterface + CT* header scan,
    # Result<A, B> Error bound, protocol associatedtype bound propagation,
    # FoundationModels.Tool Output bound, and Task<Success, ...> @unchecked Sendable).
    "AppIntentsTypeSupport",
    "BrowserEngineKit",
    "ManagedAppDistribution",
    "MediaToolbox",
    "PDFKit",
    "WeatherKit",
    "_CoreSpotlight_FoundationModels",
    "_MusicKit_SwiftUI",
    "_PermissionKit_AppKit",
    "_PhotosUI_SwiftUI",
    "_SpatialPreview_USDKit",
    "_Vision_FoundationModels",
    # Added after Batch 6 fixes (Transferable/InstanceDisplayRepresentable/
    # IntentValueConvertible synthesis + _IntentValue EmptyResolverSpecification,
    # AppExtensionScene body: Never + nonisolated Codable on @MainActor UI types,
    # circular-import guard in resolveImports, generic prefix/postfix operators,
    # @_exported public import resolution, and nested NSCoding @objc names).
    "DeveloperToolsSupport",
    "IdentityDocumentServicesUI",
    "VisualIntelligence",
    "_CompositorServices_SwiftUI",
    "_Contacts_AppIntents",
    "_GeoToolbox_AppIntents",
    "_LinkPresentation_AppIntents",
    "_ManagedAppDistribution_SwiftUI",
    "_MediaIntents_AppIntents",
    "_PhotosUI_WidgetKit",
    "_Photos_AppIntents",
    "_SharedWithYou_AppIntents",
    # Added after Batch 7 fixes (NSManagedObject upgrade + Set<A> Hashable bound,
    # Span/MutableSpan ~Escapable/@_lifetime inference, _-prefixed func stub skip,
    # transitive Hashable/Equatable synthesis on plain classes, ExtensionKit View
    # associatedtype fallback, and CoreLocation/ImageIO/CoreMotion fragment imports).
    "AVFAudio",
    "Contacts",
    "ExtensionKit",
    "PhotosUI",
    "RelevanceKit",
    # Added after Batch 8 fixes (defaultReturnValue closing-delimiter check, shadowed
    # enclosing ancestor qualification, SwiftUI.Gesture body: Never, @_originallyDefinedIn
    # qualifier preservation before SPI stubbing, and externalTypeGenericInfo @_exported
    # import fallback).
    "ComputeGraph",
    "_RealityKit_ComputeGraph",
    "_RealityKit_SwiftUI",
    # Added after Batch 9 fixes (TransferRepresentation/MapContent body: Never,
    # NSViewRepresentable EmptyView skip, generateOneExtension shadowing guard fix,
    # _ObjectiveCBridgeable self-named structs, SPI arity upgrade, RBS/private Clang
    # overlay resolution, and zero-assocType protocol A->Self substitution).
    "CoreTransferable",
    "ExtensionFoundation",
    "PencilKit",
    "_AppIntents_SwiftUI",
    # Added after Batch 10 fixes (~Swift.Copyable protocol propagation, generic base-name
    # matching in inheritProtocolMembers, PersistentModel BackingData resolution,
    # deduplicateFallbackTypealiases non-fallback deduplication, and --globals-only fallback).
    "CoreVideo",
    "SensitiveContentAnalysis",
    # Added after Batch 11 fixes (Unsafe[Mutable][Buffer]Pointer Element/Pointee rename,
    # ClosedRange/Range Comparable inference, nested-protocol qualification, pack property
    # get-only emission, Pack{repeat p} scoping, and conditional conformance synthesis).
    "ImageIO",
    "ManagedSettings",
    "MusicUnderstanding",
    # Added after Batch 12 fixes (CatalogAsset ModelCatalog guard, Combine protocol
    # qualification, concrete-witness associatedtype checks, : Self where-clause scoping,
    # and extension <ExternalType>: <Proto> synthesis for where Self == <ExternalType>).
    "MusicKit",
    # Added after Batch 14 fixes (-import-underlying-module for CoreGraphics/CoreMedia,
    # SetAlgebra+Collection Element handling, and _CMObjectiveCBridgeableWithRawValue _ObjectiveCType).
    "CoreGraphics",
    "CoreMedia",
    # Added after Batch 15 fixes (USDKit: cleanType .Object->.JSONObject, dotted nested
    # protocol witnesses, IteratorProtocol->Sequence bound, SIMDScalar storage, dual literals).
    "USDKit",
    # Added after Batch 17 fixes (CreateMLComponents: constrained-default skip in
    # inheritProtocolMembers, Set<A?> Hashable, local-protocol generic bound inference,
    # Self.Transformer.Input/.Output preservation, and where-clause assoc inference).
    "CreateMLComponents",
    # Added after small-stub recovery (SuggestedActions, CompositorServices,
    # _DeviceActivity_SwiftUI, TelephonyMessagingKit, BackgroundAssets all 0 first-pass stubs).
    "BackgroundAssets",
    "CompositorServices",
    "SuggestedActions",
    "TelephonyMessagingKit",
    "_DeviceActivity_SwiftUI",
    # Added after Batch 24-25 SelfAlign fixes (28 real frameworks now at 0 first-pass stubs).
    "ActivityKit",
    "AppIntents",
    "AuthenticationServices",
    "CloudKit",
    "DeviceActivity",
    "FamilyControls",
    "FinanceKit",
    "FinanceKitUI",
    "Foundation",
    "FoundationModels",
    "GroupActivities",
    "ImagePlayground",
    "MapKit",
    "PaperKit",
    "RealityFoundation",
    "RealityKit",
    "SensorKit",
    "StickerKit",
    "SwiftUICore",
    "WebKit",
    "WidgetKit",
    "_AppIntents_AppKit",
    "_AuthenticationServices_SwiftUI",
    "_FinanceKit_AppIntents",
    "_GroupActivities_AppKit",
    "_StoreKit_SwiftUI",
    "_USDKit_RealityKit",
    "_WebKit_SwiftUI",
    "AppKit",
    "SwiftUI",
    "_MapKit_SwiftUI",
]

SYSTEM_MODULES = {
    "Swift", "Foundation", "ObjectiveC", "os", "Dispatch", "Metal", "CoreGraphics",
    "CoreVideo", "CoreMedia", "IOSurface", "UniformTypeIdentifiers", "XPC",
    "Synchronization", "MetricKit", "Combine", "CoreAI", "CoreFoundation",
    # Standard-library modules under usr/lib/swift (not under System/Library/Frameworks),
    # so the sdk_fw existence check below never finds them and they'd otherwise get an
    # empty emit_empty_stub() with none of their real types (e.g. Observation.Observable,
    # simd.simd_quatf/simd_float4x4/simd_float3x3 -- Vision's FaceObservation.Pose.quaternion/
    # matrix needed these and got a same-named empty local stub shadowing the real module).
    "Observation", "Distributed", "simd", "Spatial", "Darwin",
}

UNDERLYING_MODULE_FRAMEWORKS = {
    "CoreVideo", "ImageIO", "CoreGraphics", "CoreMedia", "AppKit", "Foundation"
}

IMPLEMENTATION_DETAIL_FOR = {
    "RealityKit": {"RealityFoundation"},
    "AppIntents": {"AppIntentsTypeSupport"},
}

# ---------------------------------------------------------------------------
# Framework discovery
# ---------------------------------------------------------------------------

def find_public_frameworks():
    """Return dict of name -> {tbd, swiftinterface} for all qualifying public frameworks."""
    results = {}
    for fw_dir in Path(FRAMEWORKS_DIR).glob("*.framework"):
        name = fw_dir.name[:-len(".framework")]
        # Find tbd
        tbd = next((str(p) for p in [
            fw_dir / f"{name}.tbd",
            fw_dir / "Versions" / "A" / f"{name}.tbd",
        ] if p.exists()), None)
        if not tbd:
            continue
        # Find arm64*-apple-macos.swiftinterface (arm64 or arm64e)
        ifaces = list(fw_dir.rglob("arm64*-apple-macos.swiftinterface"))
        if not ifaces:
            continue
        # Prefer arm64-apple-macos over arm64e if both exist
        iface = next((str(i) for i in ifaces if "arm64e" not in str(i)), str(ifaces[0]))
        results[name] = {"tbd": tbd, "swiftinterface": iface}
    return results

# ---------------------------------------------------------------------------
# Declaration extraction from swiftinterface
# ---------------------------------------------------------------------------

def extract_declarations(swift_text):
    """
    Extract top-level and nested public declaration names from Swift source text.
    Returns (types: set[str], members: set[str]).
    types  = "TypeName" for top-level, "Outer.Inner" for nested
    members = "TypeName.memberName" or "TypeName.init(...)" etc.
    """
    types = set()
    members = set()

    # Strip comments
    swift_text = re.sub(r'//[^\n]*', '', swift_text)
    swift_text = re.sub(r'/\*.*?\*/', '', swift_text, flags=re.DOTALL)

    # Match public type declarations (struct/class/enum/protocol/extension/typealias)
    type_pattern = re.compile(
        r'(?:^|\n)\s*(?:@\S+\s+)*(?:final\s+)?(?:public|open)\s+'
        r'(?:final\s+)?(?:struct|class(?!\s+(?:func|var|let|subscript)\b)|enum|protocol|actor|extension)\s+'
        r'([A-Za-z_][A-Za-z0-9_.<>, ]*?)(?:\s*[:{<(]|\s*$)',
        re.MULTILINE
    )
    for m in type_pattern.finditer(swift_text):
        raw = m.group(1).strip()
        # Strip generic params for name only
        name = re.sub(r'<.*', '', raw).strip()
        if name and not name.startswith('_'):
            types.add(name)

    # Match public member declarations (func/var/let/init/subscript/case)
    member_pattern = re.compile(
        r'(?:^|\n)\s{4,}(?:@\S+\s+)*(?:public|open|internal\(set\))\s+'
        r'(?:static\s+|class\s+|final\s+|override\s+|mutating\s+|nonmutating\s+)*'
        r'(?:func|var|let|init|subscript|case)\s+'
        r'([A-Za-z_`][A-Za-z0-9_`]*)',
        re.MULTILINE
    )
    for m in member_pattern.finditer(swift_text):
        members.add(m.group(1).strip('`'))

    return types, members

# ---------------------------------------------------------------------------
# Symbol counting via --compare
# ---------------------------------------------------------------------------

def count_symbols_in_exports(exports_file):
    """Count lines in an exports file (each line = one symbol)."""
    try:
        with open(exports_file) as f:
            return sum(1 for l in f if l.strip())
    except FileNotFoundError:
        return 0

def run_compare(exports_file, dylib_path, stubs_out, globals_only=False):
    """Run swift-interface-gen --compare and return (missing_count, extra_count)."""
    cmd = [str(SCRIPT_DIR / "swift-interface-gen"), "--compare",
           exports_file, dylib_path, stubs_out]
    if globals_only:
        cmd.append("--globals-only")
    result = subprocess.run(
        cmd,
        capture_output=True, text=True
    )
    out = result.stdout + result.stderr
    missing = 0
    extra = 0
    for line in out.splitlines():
        m = re.match(r'--- Missing Symbols.*Count:\s*(\d+)', line)
        if m:
            missing = int(m.group(1))
        m = re.match(r'--- Extra Symbols.*Count:\s*(\d+)', line)
        if m:
            extra = int(m.group(1))
        # Also parse inline "Count:" lines
        m = re.match(r'Count:\s*(\d+)', line.strip())
        if m and missing == 0:
            missing = int(m.group(1))
            break
    # Parse from the "Generated N stubs" line
    gen_match = re.search(r'Generated (\d+) stubs', out)
    if gen_match:
        missing = int(gen_match.group(1))
    return missing, extra

# ---------------------------------------------------------------------------
# Per-framework test
# ---------------------------------------------------------------------------

def test_framework(name, tbd, swiftinterface_path, work_dir, verify_interface=False):
    """
    Run the full verification pipeline for one framework.
    Returns a result dict.
    """
    result = {
        "framework": name,
        "tbd_symbols": 0,
        "first_pass_stubs": -1,
        "silgen_shims": -1,
        "final_missing": -1,
        "type_coverage": -1.0,
        "member_coverage": -1.0,
        "apple_types": 0,
        "apple_members": 0,
        "matched_types": 0,
        "matched_members": 0,
        "interface_status": None,
        "interface_error": None,
        "error": None,
    }

    gen_iface = os.path.join(work_dir, f"{name}Interface.swift")
    exports_file = os.path.join(work_dir, f"{name}_exports.txt")
    first_pass_dylib = os.path.join(work_dir, f"{name}_fp.dylib")
    final_dylib = os.path.join(work_dir, f"{name}_final.dylib")
    stubs_s = os.path.join(work_dir, f"stubs_{name}.s")
    stubs_o = os.path.join(work_dir, f"stubs_{name}.o")
    install_name = f"/System/Library/Frameworks/{name}.framework/Versions/A/{name}"

    local_fw = os.path.join(work_dir, "LocalFrameworks")
    os.makedirs(local_fw, exist_ok=True)

    def run(cmd, **kwargs):
        return subprocess.run(cmd, capture_output=True, text=True, **kwargs)

    def _scan_balanced_angle(s, open_idx):
        """Given s[open_idx] == '<', return (close_idx, arg_count) or (-1, 0) if unbalanced."""
        depth_angle = 0
        depth_paren = 0
        depth_bracket = 0
        count = 1
        i = open_idx
        n = len(s)
        while i < n:
            ch = s[i]
            if ch == '<':
                depth_angle += 1
            elif ch == '>':
                depth_angle -= 1
                if depth_angle == 0:
                    return (i, count)
            elif ch == '(':
                depth_paren += 1
            elif ch == ')':
                if depth_paren > 0:
                    depth_paren -= 1
            elif ch == '[':
                depth_bracket += 1
            elif ch == ']':
                if depth_bracket > 0:
                    depth_bracket -= 1
            elif ch == ',' and depth_angle == 1 and depth_paren == 0 and depth_bracket == 0:
                count += 1
            i += 1
        return (-1, 0)

    def _build_stub_source(mod_name, iface_text):
        """Scan iface_text for ModName.Type references and emit matching stub declarations."""
        if not iface_text:
            return f"// empty stub for {mod_name}\n"

        tree = {}  # name -> {"children": {}, "arity": 0, "is_protocol": False, "kind": None}
        mod_prefix_pat = re.compile(rf'\b{re.escape(mod_name)}\.')
        ident_pat = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
        decl_head_pat = re.compile(r'^\s*(?:public\s+|open\s+|final\s+|indirect\s+|@\w+(?:\([^)]*\))?\s+)*(?:struct|class|enum|actor|protocol)\b[^{]*?:\s*([^{]+)')

        for raw_line in iface_text.splitlines():
            stripped = raw_line.strip()
            if stripped in (f"import {k} {mod_name}.{mod_name}" for k in ("struct", "class", "enum", "protocol")):
                tree.setdefault(mod_name, {"children": {}, "arity": 0, "is_protocol": False, "kind": None})
                continue
            stub_kind = None
            if stripped.startswith("// @stub-kind:"):
                parts = stripped[len("// @stub-kind:"):].strip().split(None, 1)
                if len(parts) == 2 and parts[0] in ("enum", "class", "struct", "protocol"):
                    stub_kind = parts[0]
                    raw_line = parts[1]
                    stripped = raw_line
                else:
                    continue
            elif stripped.startswith("// @stub-type:"):
                raw_line = stripped[len("// @stub-type:"):].strip()
                stripped = raw_line
            elif not stripped or stripped.startswith("//") or stripped.startswith("import "):
                continue
            # Identify conformance clause span if this is a type/protocol declaration line
            conf_span = None
            dm = decl_head_pat.match(raw_line)
            if dm:
                conf_span = (dm.start(1), dm.end(1))
            where_idx = raw_line.find(" where ")
            brace_idx = raw_line.find("{", where_idx) if where_idx != -1 else -1

            n_line = len(raw_line)
            for m in mod_prefix_pat.finditer(raw_line):
                pos = m.end()
                segments = []
                while pos < n_line:
                    im = ident_pat.match(raw_line, pos)
                    if not im:
                        break
                    seg_name = im.group(0)
                    pos = im.end()
                    seg_arity = 0
                    ws_pos = pos
                    while ws_pos < n_line and raw_line[ws_pos] in " \t":
                        ws_pos += 1
                    if ws_pos < n_line and raw_line[ws_pos] == '<':
                        close_idx, arg_count = _scan_balanced_angle(raw_line, ws_pos)
                        if close_idx != -1:
                            seg_arity = arg_count
                            pos = close_idx + 1
                    segments.append((seg_name, seg_arity))
                    if pos < n_line and raw_line[pos] == '.' and ident_pat.match(raw_line, pos + 1):
                        pos += 1
                    else:
                        break

                while segments and segments[-1][1] == 0 and segments[-1][0] in ("Type", "Protocol", "self"):
                    segments.pop()
                if not segments or not (segments[0][0][0].isupper() or segments[0][0].startswith("_")):
                    continue

                # Determine if leaf is referenced in a protocol context
                prefix = raw_line[:m.start()]
                is_proto = bool(re.search(r'(?:\b(?:any|some)\s+|&\s*)$', prefix))
                if not is_proto and conf_span and conf_span[0] <= m.start() < conf_span[1]:
                    is_proto = True
                if not is_proto and where_idx != -1:
                    end_w = brace_idx if brace_idx != -1 else len(raw_line)
                    if where_idx < m.start() < end_w:
                        # Check for `: Mod.Proto` in where clause
                        between = raw_line[where_idx:m.start()]
                        last_colon = between.rfind(":")
                        last_comma = between.rfind(",")
                        if last_colon > last_comma:
                            is_proto = True

                curr_map = tree
                node = None
                for seg_name, seg_arity in segments:
                    if seg_name not in curr_map:
                        curr_map[seg_name] = {"children": {}, "arity": 0, "is_protocol": False, "kind": None}
                    node = curr_map[seg_name]
                    if seg_arity > node["arity"]:
                        node["arity"] = seg_arity
                    curr_map = node["children"]
                if node is not None:
                    if is_proto:
                        node["is_protocol"] = True
                    if stub_kind is not None:
                        node["kind"] = stub_kind
                        if stub_kind == "protocol":
                            node["is_protocol"] = True

        if not tree:
            return f"// empty stub for {mod_name}\n"

        tbd_kinds = _resolve_dependency_type_kinds(mod_name)
        if tbd_kinds:
            def apply_tbd_kinds(nodes, prefix=""):
                for name, info in nodes.items():
                    rel_path = name if not prefix else f"{prefix}.{name}"
                    apply_tbd_kinds(info["children"], rel_path)
                    if info.get("kind") is not None:
                        continue
                    tbd_kind = tbd_kinds.get(rel_path)
                    if not tbd_kind:
                        continue
                    if tbd_kind == "class":
                        info["kind"] = "class"
                        info["is_protocol"] = False
                    elif tbd_kind in ("enum", "struct"):
                        if not info["is_protocol"]:
                            info["kind"] = tbd_kind
                    elif tbd_kind == "protocol":
                        if not info["children"] and info["arity"] == 0:
                            fq = f"{mod_name}.{rel_path}"
                            used_concretely = (
                                f"[{fq} :" in iface_text
                                or f"[{fq}:" in iface_text
                                or f"Set<{fq}>" in iface_text
                                or f"{fq}(" in iface_text
                            )
                            if not used_concretely:
                                info["kind"] = "protocol"
                                info["is_protocol"] = True

            apply_tbd_kinds(tree)

        def render_node(name, info, indent=""):
            children = info["children"]
            arity = info["arity"]
            kind = info.get("kind")
            is_proto = info["is_protocol"] and not children and arity == 0
            if is_proto:
                return [f"{indent}public protocol {name} {{}}"]
            gp = ""
            if arity > 0:
                letters = ["A", "B", "C", "D", "E", "F", "G"]
                params = [
                    letters[i] if (i < len(letters) and letters[i] not in children) else f"T{i}"
                    for i in range(arity)
                ]
                gp = f"<{', '.join(params)}>"
            err = "Swift.Error, " if name.endswith("Error") else ""
            if kind == "enum":
                if not children:
                    return [f"{indent}public enum {name}{gp}: {err}Hashable, Codable, Sendable {{ case _stub }}"]
                lines = [f"{indent}public enum {name}{gp}: {err}Hashable, Codable, Sendable {{", f"{indent}    case _stub"]
                for cname in sorted(children.keys()):
                    lines.extend(render_node(cname, children[cname], indent + "    "))
                lines.append(f"{indent}}}")
                return lines
            if kind == "class":
                lines = [
                    f"{indent}open class {name}{gp}: {err}Hashable, @unchecked Sendable {{",
                    f"{indent}    public init() {{}}",
                    f"{indent}    public static func == (lhs: {name}, rhs: {name}) -> Swift.Bool {{ false }}",
                    f"{indent}    public func hash(into hasher: inout Swift.Hasher) {{}}",
                ]
                for cname in sorted(children.keys()):
                    lines.extend(render_node(cname, children[cname], indent + "    "))
                lines.append(f"{indent}}}")
                return lines
            if not children:
                return [f"{indent}public struct {name}{gp}: {err}Hashable, Codable, Sendable {{}}"]
            lines = [f"{indent}public struct {name}{gp}: {err}Hashable, Codable, Sendable {{"]
            for cname in sorted(children.keys()):
                lines.extend(render_node(cname, children[cname], indent + "    "))
            lines.append(f"{indent}}}")
            return lines

        # Prune nested types that are already declared by `extension <mod_name>.<ParentPath>`
        # in iface_text so the stub does not introduce an ambiguous duplicate (e.g.
        # RealityKit's `extension RealityFoundation.ParticleEmitterComponent { public enum Timing }`).
        ext_pat = re.compile(rf'^\s*extension\s+{re.escape(mod_name)}\.([A-Za-z_][A-Za-z0-9_.]*)\s*(?::|\{{|where\b)')
        nested_decl_pat = re.compile(r'^\s*(?:public\s+|open\s+|final\s+|indirect\s+|@\w+(?:\([^)]*\))?\s+)*(?:enum|struct|class|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)\b')
        ext_depth = None
        ext_parent = None
        brace_depth = 0
        for raw_line in iface_text.splitlines():
            if ext_depth is None:
                em = ext_pat.match(raw_line)
                if em:
                    ext_parent = em.group(1)
                    ext_depth = brace_depth
            elif brace_depth == ext_depth + 1:
                nm = nested_decl_pat.match(raw_line)
                if nm and ext_parent:
                    nested_name = nm.group(1)
                    segs = ext_parent.split(".")
                    node_map = tree
                    target_info = None
                    for idx, seg in enumerate(segs):
                        info = node_map.get(seg)
                        if info is None:
                            break
                        if idx == len(segs) - 1:
                            target_info = info
                        else:
                            node_map = info["children"]
                    if target_info is not None and nested_name in target_info["children"]:
                        del target_info["children"][nested_name]
            brace_depth += raw_line.count("{") - raw_line.count("}")
            if ext_depth is not None and brace_depth <= ext_depth:
                ext_depth = None
                ext_parent = None

        out_lines = [f"// auto-generated stub for {mod_name}"]
        for tname in sorted(tree.keys()):
            out_lines.extend(render_node(tname, tree[tname]))
        return "\n".join(out_lines) + "\n"

    def emit_empty_stub(mod_name, iface_text="", visited=None):
        """Emit a minimal Swift stub framework so `import ModName` resolves.

        If a real, already-built framework for this module exists in the project's
        own LocalFrameworks/ (built by orchestrate.py's private-target pipeline, e.g.
        FeatureFlags), copy that instead of an empty stub — an empty stub would be
        missing every real declaration (e.g. HealthKit's `FeatureFlags.FeatureFlagsKey`
        conformance), causing spurious "no type named X in module" errors.

        If it doesn't exist yet (e.g. a from-scratch checkout that hasn't run
        run_regression_tests.py first) but it's one of orchestrate.py's known private
        targets, build it now instead of requiring the caller to run orchestrate.py
        separately -- keeps this script self-contained and order-independent.
        """
        if visited is None:
            visited = set()
        if mod_name in visited:
            return
        visited.add(mod_name)

        project_fw = str(SCRIPT_DIR / "LocalFrameworks" / f"{mod_name}.framework")
        fw = os.path.join(local_fw, f"{mod_name}.framework")
        is_target_dep = mod_name in orchestrate.TARGET_FRAMEWORKS
        copied_project_fw = False
        with _dep_build_lock:
            if is_target_dep and not orchestrate.is_framework_fully_built(mod_name, is_stub=False):
                try:
                    orchestrate.build_framework(mod_name)
                except Exception as e:
                    print(f"    (could not build private dependency {mod_name}, "
                          f"falling back to empty stub: {e})")
            if orchestrate.is_framework_fully_built(mod_name, is_stub=not is_target_dep):
                shutil.copytree(project_fw, fw, dirs_exist_ok=True)
                copied_project_fw = True
        if copied_project_fw:
            # Also resolve transitive private-module imports from the copied swiftinterface(s)
            # (e.g. GenerativeFunctionsFoundation -> AppleIntelligenceReporting, FeatureFlags).
            for iface_path in Path(fw).rglob("*.swiftinterface"):
                try:
                    iface_lines = iface_path.read_text().splitlines()
                except OSError:
                    continue
                for line in iface_lines:
                    if not line.startswith("import "):
                        continue
                    dep = line[len("import "):].strip()
                    if not dep or " " in dep or dep in SYSTEM_MODULES or dep.startswith("_"):
                        continue
                    top_dep = dep.split(".")[0]
                    if top_dep in SYSTEM_MODULES:
                        continue
                    if os.path.exists(os.path.join(SDK_ROOT, "System", "Library", "Frameworks",
                                                   f"{top_dep}.framework")):
                        continue
                    if not os.path.exists(os.path.join(local_fw, f"{dep}.framework")):
                        emit_empty_stub(dep, visited=visited)
            return
        mod_dir = os.path.join(fw, "Modules", f"{mod_name}.swiftmodule")
        os.makedirs(mod_dir, exist_ok=True)
        src = os.path.join(work_dir, f"_stub_{mod_name}.swift")
        with open(src, "w") as f:
            f.write(_build_stub_source(mod_name, iface_text))
        lib = os.path.join(fw, mod_name)
        iface = os.path.join(mod_dir, "arm64-apple-macos.swiftinterface")
        mod = os.path.join(mod_dir, "arm64-apple-macos.swiftmodule")
        run(["swiftc", "-emit-module", "-module-name", mod_name, src,
             "-enable-library-evolution", "-language-mode", "6",
             "-sdk", SDK_ROOT,
             "-emit-module-interface-path", iface, "-o", mod])
        run(["swiftc", "-emit-library", "-o", lib, src,
             "-enable-library-evolution", "-module-name", mod_name,
             "-sdk", SDK_ROOT, "-language-mode", "6",
             "-Xlinker", "-install_name",
             "-Xlinker", f"/System/Library/Frameworks/{mod_name}.framework/{mod_name}",
             "-Xlinker", "-not_for_dyld_shared_cache"])

    try:
        # 1. Generate interface from TBD
        # swift-interface-gen's exports.txt/ObjC-bridge-file writes are hardcoded relative to
        # its own process cwd (not passed as explicit paths) -- run it from this call's already-
        # per-framework work_dir so those land there instead of leaking into the repo root.
        r = run([str(SCRIPT_DIR / "swift-interface-gen"), tbd, "--self-align"], cwd=work_dir)
        if r.returncode != 0:
            result["error"] = f"generate failed: {r.stderr[:300]}"
            return result
        with open(gen_iface, "w") as f:
            f.write(r.stdout)

        # Count TBD symbols (from exports file written by generator, already at exports_file
        # since the generator now runs with cwd=work_dir)
        if os.path.exists(exports_file):
            result["tbd_symbols"] = count_symbols_in_exports(exports_file)
        else:
            result["error"] = "no exports file generated"
            return result

        # 1b. Emit empty stubs for private modules imported by the generated interface
        #     (Cat E: FeatureFlags, AudioAnalytics, StateReporting, etc.)
        iface_text = open(gen_iface).read()
        for line in iface_text.splitlines():
            if not line.startswith("import "): continue
            mod = line[len("import "):].strip()
            if not mod or " " in mod or mod in SYSTEM_MODULES: continue
            # Skip if available as a real framework in the SDK (including submodules like IOKit.hid)
            top_mod = mod.split(".")[0]
            if top_mod in SYSTEM_MODULES: continue
            sdk_fw = os.path.join(SDK_ROOT, "System", "Library", "Frameworks",
                                   f"{top_mod}.framework")
            if os.path.exists(sdk_fw) and mod not in IMPLEMENTATION_DETAIL_FOR.get(name, set()): continue
            stub_fw = os.path.join(local_fw, f"{mod}.framework")
            if not os.path.exists(stub_fw):
                emit_empty_stub(mod, iface_text=iface_text)

        # 1c. Pass ObjC bridge header if generated alongside the interface (Cat F)
        bridge_h = os.path.join(work_dir, f"{name}Interface_bridge.h")
        bridge_m = os.path.join(work_dir, f"{name}Interface_bridge.m")
        bridge_o = os.path.join(work_dir, f"{name}Interface_bridge.o")
        selfalign_swift = os.path.join(work_dir, f"{name}Interface_selfalign.swift")
        selfalign_o = os.path.join(work_dir, f"{name}Interface_selfalign.o")
        extra_compile_flags = []
        extra_objs = []
        if name in UNDERLYING_MODULE_FRAMEWORKS:
            extra_compile_flags = ["-import-underlying-module"]
        elif os.path.exists(bridge_h):
            extra_compile_flags = ["-import-objc-header", bridge_h]
            if os.path.exists(bridge_m):
                clang_cmd = [
                    "clang", "-c", bridge_m, "-o", bridge_o,
                    "-isysroot", SDK_ROOT,
                    "-fobjc-arc"
                ]
                r = run(clang_cmd)
                if r.returncode != 0:
                    result["error"] = f"compile bridge.m failed: {r.stderr[:200]}"
                    return result
                extra_objs.append(bridge_o)

        if os.path.exists(selfalign_swift):
            r_sa = run([
                "swiftc", "-c", selfalign_swift, "-o", selfalign_o,
                "-sdk", SDK_ROOT, "-module-name", f"{name}_SelfAlign",
                "-language-mode", "6",
            ])
            if r_sa.returncode != 0:
                result["error"] = f"compile selfalign.swift failed: {r_sa.stderr[:200]}"
                return result
            extra_objs.append(selfalign_o)

        # 2. Compile first-pass dylib (no exports list, undefined=dynamic_lookup)
        compile_cmd = [
            "swiftc", "-emit-library", "-o", first_pass_dylib,
            gen_iface,
            "-enable-library-evolution", "-module-name", name,
            "-F", local_fw, "-sdk", SDK_ROOT,
            "-language-mode", "6",
            "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup",
            "-Xlinker", "-not_for_dyld_shared_cache",
            "-Xlinker", "-install_name", "-Xlinker", install_name,
            "-enable-experimental-feature", "NonescapableTypes",
            "-enable-experimental-feature", "Lifetimes",
        ] + extra_compile_flags + extra_objs
        r = run(compile_cmd)
        if r.returncode != 0 or not os.path.exists(first_pass_dylib):
            print(f"\n--- Compilation failed for {name} ---")
            print(r.stderr)
            first_err = next((l for l in r.stderr.splitlines() if 'error:' in l and 'note:' not in l), r.stderr)
            result["error"] = f"first-pass compile failed: {first_err}"
            return result

        # 3. Count first-pass missing symbols
        first_missing, _ = run_compare(exports_file, first_pass_dylib, stubs_s)
        result["first_pass_stubs"] = first_missing

        # 4. Assemble stubs and build final dylib
        if first_missing > 0 and os.path.exists(stubs_s) and os.path.getsize(stubs_s) > 10:
            r = run(["clang", "-c", stubs_s, "-o", stubs_o])
            if r.returncode != 0:
                result["error"] = f"assemble stubs failed: {r.stderr[:200]}"
                return result
            extra_objs.append(stubs_o)

        def _build_final_cmd():
            return [
                "swiftc", "-emit-library", "-o", final_dylib,
                gen_iface,
                "-enable-library-evolution", "-module-name", name,
                "-F", local_fw, "-sdk", SDK_ROOT,
                "-language-mode", "6",
                "-Xlinker", "-not_for_dyld_shared_cache",
                "-Xlinker", "-install_name", "-Xlinker", install_name,
                "-Xlinker", "-exported_symbols_list", "-Xlinker", exports_file,
                "-enable-experimental-feature", "NonescapableTypes",
                "-enable-experimental-feature", "Lifetimes",
            ] + extra_objs + extra_compile_flags + (
                ["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"]
                if "-import-underlying-module" in extra_compile_flags else []
            )

        r = run(_build_final_cmd())
        if (r.returncode != 0 or not os.path.exists(final_dylib)) and "Undefined symbols for architecture" in r.stderr:
            first_missing, _ = run_compare(exports_file, first_pass_dylib, stubs_s, globals_only=True)
            if first_missing > 0 and os.path.exists(stubs_s) and os.path.getsize(stubs_s) > 10:
                r_asm = run(["clang", "-c", stubs_s, "-o", stubs_o])
                if r_asm.returncode != 0:
                    result["error"] = f"assemble stubs failed: {r_asm.stderr[:200]}"
                    return result
                if stubs_o not in extra_objs:
                    extra_objs.append(stubs_o)
                result["first_pass_stubs"] = first_missing
                r = run(_build_final_cmd())
        if r.returncode != 0 or not os.path.exists(final_dylib):
            result["error"] = f"final compile failed: {r.stderr[:300]}"
            return result

        # 5. Verify final symbol alignment
        dummy_stubs = os.path.join(work_dir, "dummy.s")
        final_missing, _ = run_compare(exports_file, final_dylib, dummy_stubs)
        result["final_missing"] = final_missing

        # 6. Declaration coverage: compare our generated interface vs Apple's swiftinterface
        with open(swiftinterface_path) as f:
            apple_text = f.read()
        with open(gen_iface) as f:
            gen_text = f.read()

        sidecar_text = ""
        if os.path.exists(selfalign_swift):
            with open(selfalign_swift) as f:
                sidecar_text = f.read()
        result["silgen_shims"] = len(re.findall(r'@_silgen_name\(', gen_text)) + len(re.findall(r'@_silgen_name\(', sidecar_text))

        apple_types, apple_members = extract_declarations(apple_text)
        gen_types, gen_members = extract_declarations(gen_text)

        result["apple_types"] = len(apple_types)
        result["apple_members"] = len(apple_members)
        result["matched_types"] = len(apple_types & gen_types)
        result["matched_members"] = len(apple_members & gen_members)

        if apple_types:
            result["type_coverage"] = round(
                100.0 * result["matched_types"] / result["apple_types"], 1)
        if apple_members:
            result["member_coverage"] = round(
                100.0 * result["matched_members"] / result["apple_members"], 1)

        # 7. Optional .swiftinterface emit + client-import verification (--verify-interface)
        if verify_interface:
            def _first_meaningful_error(stderr_text):
                errs = [
                    l.strip() for l in stderr_text.splitlines()
                    if "error:" in l and "note:" not in l
                ]
                specific = [
                    l for l in errs
                    if "emit-module command failed" not in l
                    and "verify-emitted-module-interface command failed" not in l
                ]
                if specific:
                    return specific[0]
                if errs:
                    return errs[0]
                return stderr_text.strip()[:200]

            fw_dir = os.path.join(local_fw, f"{name}.framework")
            mod_dir = os.path.join(fw_dir, "Modules", f"{name}.swiftmodule")
            os.makedirs(mod_dir, exist_ok=True)
            emit_extra = []
            if "-import-underlying-module" in extra_compile_flags:
                sdk_fw = os.path.join(SDK_ROOT, "System", "Library", "Frameworks", f"{name}.framework")
                for sub in ("Headers", "PrivateHeaders", "Frameworks"):
                    src_sub = os.path.join(sdk_fw, sub)
                    dst_sub = os.path.join(fw_dir, sub)
                    if os.path.exists(src_sub) and not os.path.exists(dst_sub):
                        os.symlink(src_sub, dst_sub)
                src_mm = os.path.join(sdk_fw, "Modules", "module.modulemap")
                dst_mm = os.path.join(fw_dir, "Modules", "module.modulemap")
                if os.path.exists(src_mm) and not os.path.exists(dst_mm):
                    os.symlink(src_mm, dst_mm)
                emit_extra = ["-import-underlying-module"]
            elif os.path.exists(bridge_h):
                hdr_dir = os.path.join(fw_dir, "Headers")
                os.makedirs(hdr_dir, exist_ok=True)
                shutil.copy(bridge_h, os.path.join(hdr_dir, f"{name}.h"))
                with open(os.path.join(fw_dir, "Modules", "module.modulemap"), "w") as mf:
                    mf.write(
                        f'framework module {name} {{\n'
                        f'  umbrella header "{name}.h"\n'
                        f'  export *\n'
                        f'  module * {{ export * }}\n'
                        f'}}\n'
                    )
                emit_extra = ["-import-underlying-module"]

            iface_path = os.path.join(mod_dir, "arm64-apple-macos.swiftinterface")
            mod_path = os.path.join(mod_dir, "arm64-apple-macos.swiftmodule")
            emit_cmd = [
                "swiftc", "-emit-module", "-module-name", name, gen_iface,
                "-enable-library-evolution", "-language-mode", "6",
                "-F", local_fw, "-sdk", SDK_ROOT,
                "-emit-module-interface-path", iface_path,
                "-o", mod_path,
                "-Xfrontend", "-disable-cross-import-overlays",
                "-enable-experimental-feature", "NonescapableTypes",
                "-enable-experimental-feature", "Lifetimes",
            ] + emit_extra
            r_emit = run(emit_cmd)
            if r_emit.returncode != 0 or not os.path.exists(iface_path):
                result["interface_status"] = "EMIT_FAIL"
                result["interface_error"] = _first_meaningful_error(r_emit.stderr)
            else:
                if os.path.exists(mod_path):
                    os.remove(mod_path)
                client_swift = os.path.join(work_dir, "_client_import.swift")
                with open(client_swift, "w") as cf:
                    cf.write(f"import {name}\n")
                client_cmd = [
                    "swiftc", "-typecheck", client_swift,
                    "-F", local_fw, "-sdk", SDK_ROOT,
                    "-language-mode", "6",
                    "-module-cache-path", os.path.join(work_dir, "module_cache"),
                ]
                r_cli = run(client_cmd)
                if r_cli.returncode == 0:
                    result["interface_status"] = "PASS"
                else:
                    result["interface_status"] = "IMPORT_FAIL"
                    result["interface_error"] = _first_meaningful_error(r_cli.stderr)

    except Exception as e:
        result["error"] = str(e)

    return result

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description="Verify swift-interface-gen against public SDK frameworks")
    parser.add_argument("--frameworks", help="Comma-separated list of frameworks to test")
    parser.add_argument("--baseline", action="store_true", help="Save results as baseline")
    parser.add_argument("--compare-baseline", action="store_true", help="Compare against saved baseline")
    parser.add_argument("--jobs", type=int, default=4, help="Parallel workers")
    parser.add_argument("--all", action="store_true", help="Test all public Swift frameworks")
    parser.add_argument("--verify-interface", action="store_true",
                        help="Emit .swiftinterface for each framework and verify a client file can import it")
    parser.add_argument("--keep-temp", action="store_true",
                        help="Preserve temporary build directory after completion (for debugging)")
    args = parser.parse_args()

    # Build framework map
    all_fw = find_public_frameworks()
    print(f"Discovered {len(all_fw)} public Swift frameworks in SDK")

    if args.frameworks:
        selected = {n: all_fw[n] for n in args.frameworks.split(",") if n in all_fw}
        missing_names = [n for n in args.frameworks.split(",") if n not in all_fw]
        if missing_names:
            print(f"WARNING: not found: {missing_names}")
    elif args.all:
        selected = all_fw
    else:
        selected = {n: all_fw[n] for n in CURATED if n in all_fw}
        not_found = [n for n in CURATED if n not in all_fw]
        if not_found:
            print(f"NOTE: curated frameworks not in SDK: {not_found}")

    print(f"Testing {len(selected)} frameworks with {args.jobs} workers\n")
    if args.verify_interface:
        print(f"{'Framework':<30} {'TBD syms':>9} {'1st-pass':>9} {'shims':>7} {'final':>7} {'type%':>7} {'member%':>8}  {'status':<6}  {'iface':<11}")
        print("-" * 106)
    else:
        print(f"{'Framework':<30} {'TBD syms':>9} {'1st-pass':>9} {'shims':>7} {'final':>7} {'type%':>7} {'member%':>8}  status")
        print("-" * 93)

    results = []
    work_root = tempfile.mkdtemp(prefix="verify_public_")

    try:
        def run_one(name_info):
            name, info = name_info
            work_dir = os.path.join(work_root, name)
            os.makedirs(work_dir, exist_ok=True)
            try:
                return test_framework(name, info["tbd"], info["swiftinterface"], work_dir,
                                      verify_interface=args.verify_interface)
            finally:
                if not args.keep_temp:
                    shutil.rmtree(work_dir, ignore_errors=True)

        with ThreadPoolExecutor(max_workers=args.jobs) as ex:
            futures = {ex.submit(run_one, item): item[0] for item in selected.items()}
            for fut in as_completed(futures):
                r = fut.result()
                results.append(r)
                name = r["framework"]
                err = r["error"]
                fp = r["first_pass_stubs"]
                sh = r.get("silgen_shims", -1)
                fin = r["final_missing"]
                tbd = r["tbd_symbols"]
                tc = r["type_coverage"]
                mc = r["member_coverage"]
                status = "ERROR" if err else ("PASS" if fin == 0 else "MISS")
                fp_str = str(fp) if fp >= 0 else "?"
                sh_str = str(sh) if sh >= 0 else "?"
                fin_str = str(fin) if fin >= 0 else "?"
                tc_str = f"{tc}%" if tc >= 0 else "?"
                mc_str = f"{mc}%" if mc >= 0 else "?"
                if args.verify_interface:
                    ist = r.get("interface_status") or "?"
                    print(f"  {name:<28} {tbd:>9} {fp_str:>9} {sh_str:>7} {fin_str:>7} {tc_str:>7} {mc_str:>8}  {status:<6}  {ist:<11}")
                else:
                    print(f"  {name:<28} {tbd:>9} {fp_str:>9} {sh_str:>7} {fin_str:>7} {tc_str:>7} {mc_str:>8}  {status}")
                if err:
                    # Strip leading file path from compile errors for readability
                    err_display = err
                    if "error:" in err:
                        parts = err.split("error:", 1)
                        err_display = "error:" + parts[1] if len(parts) > 1 else err
                    print(f"    ↳ {err_display[:160]}")
                elif args.verify_interface and r.get("interface_status") != "PASS":
                    ierr = r.get("interface_error") or ""
                    print(f"    ↳ iface: {ierr[:150]}")

        # Sort results by framework name
        results.sort(key=lambda r: r["framework"])

        print("\n" + "=" * (106 if args.verify_interface else 93))
        passed = sum(1 for r in results if r["final_missing"] == 0 and not r["error"])
        errors = sum(1 for r in results if r["error"])
        missing = sum(1 for r in results if r["final_missing"] != 0 and not r["error"])
        total_fp = sum(r["first_pass_stubs"] for r in results if r["first_pass_stubs"] >= 0)
        total_shims = sum(r["silgen_shims"] for r in results if r.get("silgen_shims", -1) >= 0)
        total_fin = sum(r["final_missing"] for r in results if r["final_missing"] >= 0)
        avg_tc = sum(r["type_coverage"] for r in results if r["type_coverage"] >= 0)
        n_tc = sum(1 for r in results if r["type_coverage"] >= 0)
        avg_mc = sum(r["member_coverage"] for r in results if r["member_coverage"] >= 0)
        n_mc = sum(1 for r in results if r["member_coverage"] >= 0)

        print(f"Results: {passed}/{len(results)} PASS, {missing} with missing symbols, {errors} errors")
        print(f"Total first-pass stubs: {total_fp}, Total @_silgen_name shims: {total_shims}, Total final missing: {total_fin}")
        iface_fail = 0
        if args.verify_interface:
            iface_pass = sum(1 for r in results if r.get("interface_status") == "PASS")
            emit_fail = sum(1 for r in results if r.get("interface_status") == "EMIT_FAIL")
            import_fail = sum(1 for r in results if r.get("interface_status") == "IMPORT_FAIL")
            iface_fail = len(results) - iface_pass
            print(f"Interface verification: {iface_pass}/{len(results)} PASS ({emit_fail} emit fail, {import_fail} import fail)")
        if n_tc:
            print(f"Avg type coverage:   {avg_tc/n_tc:.1f}%")
        if n_mc:
            print(f"Avg member coverage: {avg_mc/n_mc:.1f}%")

        # Write JSON results
        output_file = "public_fw_baseline.json" if args.baseline else "public_fw_results.json"
        with open(output_file, "w") as f:
            json.dump(results, f, indent=2)
        print(f"\nResults written to {output_file}")

        # Compare with baseline if requested
        if args.compare_baseline and os.path.exists("public_fw_baseline.json"):
            with open("public_fw_baseline.json") as f:
                baseline = {r["framework"]: r for r in json.load(f)}
            print("\n--- Regression vs baseline ---")
            regressions = []
            for r in results:
                b = baseline.get(r["framework"])
                if not b:
                    continue
                # A framework that used to pass and now errors out (compile/generate failure) has -1
                # stub counts on one side, so the numeric deltas below can't see it.
                if not b["error"] and b["final_missing"] == 0 and (r["error"] or r["final_missing"] != 0):
                    why = (r["error"] or f"{r['final_missing']} missing symbols").splitlines()[0][:100]
                    regressions.append(f"  {r['framework']}: was PASS, now fails ({why})")
                fp_delta = (r["first_pass_stubs"] - b["first_pass_stubs"]) if r["first_pass_stubs"] >= 0 and b["first_pass_stubs"] >= 0 else None
                fin_delta = (r["final_missing"] - b["final_missing"]) if r["final_missing"] >= 0 and b["final_missing"] >= 0 else None
                r_sh = r.get("silgen_shims", -1)
                b_sh = b.get("silgen_shims", -1)
                sh_delta = (r_sh - b_sh) if r_sh >= 0 and b_sh >= 0 else None
                if fp_delta and fp_delta > 0:
                    regressions.append(f"  {r['framework']}: first-pass stubs +{fp_delta} ({b['first_pass_stubs']} → {r['first_pass_stubs']})")
                if sh_delta and sh_delta > 0:
                    regressions.append(f"  {r['framework']}: @_silgen_name shims +{sh_delta} ({b_sh} → {r_sh})")
                if fin_delta and fin_delta > 0:
                    regressions.append(f"  {r['framework']}: final missing +{fin_delta} ({b['final_missing']} → {r['final_missing']})")
            if regressions:
                print("REGRESSIONS FOUND:")
                for reg in regressions:
                    print(reg)
            else:
                print("No regressions vs baseline.")

        return 0 if (missing == 0 and errors == 0 and iface_fail == 0) else 1
    finally:
        if args.keep_temp:
            print(f"\nTemp files preserved in: {work_root}")
        else:
            shutil.rmtree(work_root, ignore_errors=True)

if __name__ == "__main__":
    sys.exit(main())
