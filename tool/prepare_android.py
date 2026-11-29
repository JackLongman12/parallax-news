#!/usr/bin/env python3
"""Patch the `flutter create`-generated Android project with what this app needs.

Run from the repo root after:
  flutter create --platforms=android --org com.parallaxnews --project-name parallax_news .
  flutter pub get
Idempotent: safe to run more than once.
"""
import json
import pathlib
import re
import sys
from urllib.parse import urlparse, unquote

ROOT = pathlib.Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "android/app/src/main/AndroidManifest.xml"
RES_XML = ROOT / "android/app/src/main/res/xml"

PERMISSIONS = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.REQUEST_INSTALL_PACKAGES",
    # Android 12+: lets the app install its OWN updates without the confirm prompt.
    "android.permission.UPDATE_PACKAGES_WITHOUT_USER_ACTION",
]

# Receives the result of an update install session (UpdateInstaller.kt).
INSTALL_RECEIVER = """        <receiver android:name=".InstallReceiver" android:exported="false" />
"""

PROVIDER = """        <provider
            android:name="sk.fourq.otaupdate.OtaUpdateFileProvider"
            android:authorities="${applicationId}.ota_update_provider"
            android:exported="false"
            android:grantUriPermissions="true">
            <meta-data
                android:name="android.support.FILE_PROVIDER_PATHS"
                android:resource="@xml/filepaths" />
        </provider>
"""

FILEPATHS = """<?xml version="1.0" encoding="utf-8"?>
<paths>
    <external-files-path name="external_files" path="." />
    <external-path name="external_download" path="Download" />
    <files-path name="files" path="." />
    <cache-path name="cache" path="." />
</paths>
"""

QUERIES = """        <intent>
            <action android:name="android.intent.action.VIEW" />
            <data android:scheme="https" />
        </intent>
"""


def plugin_declares_provider() -> bool:
    """True if the resolved ota_update plugin already ships its own FileProvider."""
    cfg = ROOT / ".dart_tool/package_config.json"
    if not cfg.exists():
        return False
    for pkg in json.loads(cfg.read_text(encoding="utf-8"))["packages"]:
        if pkg["name"] != "ota_update":
            continue
        uri = pkg["rootUri"]
        path = pathlib.Path(unquote(urlparse(uri).path)) if uri.startswith("file:") else (cfg.parent / uri)
        if sys.platform == "win32" and str(path).startswith("\\"):
            path = pathlib.Path(str(path).lstrip("\\"))
        m = path / "android/src/main/AndroidManifest.xml"
        if m.exists() and "<provider" in m.read_text(encoding="utf-8"):
            print("ota_update ships its own provider; not adding one")
            return True
    return False


def main() -> None:
    if not MANIFEST.exists():
        sys.exit(f"{MANIFEST} not found - run flutter create first")
    text = MANIFEST.read_text(encoding="utf-8")

    for perm in PERMISSIONS:
        tag = f'<uses-permission android:name="{perm}" />'
        if perm not in text:
            text = text.replace("<application", f"{tag}\n    <application", 1)

    text = re.sub(r'android:label="[^"]*"', 'android:label="Parallax News"', text, count=1)

    # One task only. With Flutter's default "singleTop", tapping "Open" in
    # the installer after an update (or a home-screen widget) starts a second
    # copy, so Recents shows Parallax twice.
    text = text.replace('android:launchMode="singleTop"', 'android:launchMode="singleTask"')
    if 'android:launchMode="singleTask"' not in text:
        sys.exit("MainActivity launchMode not found in AndroidManifest.xml")

    # Never allow plain-HTTP traffic; all providers are HTTPS.
    if "usesCleartextTraffic" not in text:
        text = text.replace("<application", '<application\n        android:usesCleartextTraffic="false"', 1)
    # Don't let adb backups copy reading history / learned profile off the phone.
    if "android:allowBackup" not in text:
        text = text.replace("<application", '<application\n        android:allowBackup="false"', 1)

    if ".InstallReceiver" not in text:
        text = text.replace("</application>", INSTALL_RECEIVER + "    </application>", 1)

    if "OtaUpdateFileProvider" not in text and not plugin_declares_provider():
        text = text.replace("</application>", PROVIDER + "    </application>", 1)
        RES_XML.mkdir(parents=True, exist_ok=True)
        (RES_XML / "filepaths.xml").write_text(FILEPATHS, encoding="utf-8")

    if 'android:scheme="https"' not in text:
        if "<queries>" in text:
            text = text.replace("<queries>", "<queries>\n" + QUERIES, 1)
        else:
            text = text.replace("</manifest>", "    <queries>\n" + QUERIES + "    </queries>\n</manifest>", 1)

    text = add_widgets(text)
    MANIFEST.write_text(text, encoding="utf-8")
    print("AndroidManifest.xml patched")
    patch_main_activity()
    patch_gradle()
    patch_genai()


MAIN_ACTIVITY_BODY = """class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        GenAiBridge.register(this, flutterEngine)
        UpdateInstaller.register(this, flutterEngine)
    }
}
"""


def patch_main_activity() -> None:
    """Register the on-device AI channel (GenAiBridge.kt is copied by add_widgets)."""
    found = list((ROOT / "android/app/src/main/kotlin").rglob("MainActivity.kt"))
    if not found:
        sys.exit("MainActivity.kt not found")
    kt = found[0]
    text = kt.read_text(encoding="utf-8")
    if "GenAiBridge.register" in text:
        return
    text, n = re.subn(r"class MainActivity\s*:\s*FlutterActivity\(\)\s*(\{\s*\})?\s*", MAIN_ACTIVITY_BODY, text, count=1)
    if n != 1:
        sys.exit("unexpected MainActivity.kt layout; update patch_main_activity")
    imports = "import io.flutter.embedding.engine.FlutterEngine\n"
    if imports not in text:
        text = text.replace("import io.flutter.embedding.android.FlutterActivity\n", "import io.flutter.embedding.android.FlutterActivity\n" + imports, 1)
    kt.write_text(text, encoding="utf-8")
    print("MainActivity.kt patched (GenAiBridge)")


def patch_genai() -> None:
    """ML Kit GenAI Prompt API (Gemini Nano) needs API 26+ and the ML Kit dependency."""
    kts = ROOT / "android/app/build.gradle.kts"
    groovy = ROOT / "android/app/build.gradle"
    gradle = kts if kts.exists() else groovy
    text = gradle.read_text(encoding="utf-8")
    if "genai-prompt" in text:
        return
    if gradle == kts:
        text = re.sub(r"minSdk\s*=\s*[^\n]+", "minSdk = 26", text, count=1)
        text += '\ndependencies {\n    implementation("com.google.mlkit:genai-prompt:1.0.0-beta4")\n}\n'
    else:
        text = re.sub(r"minSdk(Version)?\s+[^\n]+", "minSdkVersion 26", text, count=1)
        text += "\ndependencies {\n    implementation 'com.google.mlkit:genai-prompt:1.0.0-beta4'\n}\n"
    if "minSdk" not in text:
        sys.exit("could not find minSdk in " + str(gradle))
    gradle.write_text(text, encoding="utf-8")
    print(f"{gradle.name} patched (ML Kit GenAI Prompt, minSdk 26)")
    # Release builds run R8, which strips/renames classes ML Kit GenAI and AICore look up
    # at runtime (a NullPointerException on the phone). Flutter's Gradle plugin picks up
    # android/app/proguard-rules.pro automatically.
    rules = gradle.parent / "proguard-rules.pro"
    keep = (
        "-keep class com.google.mlkit.genai.** { *; }\n"
        "-keep class com.google.ai.edge.aicore.** { *; }\n"
        "-keep class com.google.android.apps.aicore.** { *; }\n"
        "-keep class com.google.mlkit.common.** { *; }\n"
        "-keep class com.google.android.gms.internal.mlkit_genai** { *; }\n"
        "-keep class com.google.android.gms.common.** { *; }\n"
        "-keep class com.parallaxnews.parallax_news.GenAiBridge { *; }\n"
        "-dontwarn com.google.mlkit.genai.**\n"
        "-dontwarn com.google.ai.edge.aicore.**\n"
    )
    old = rules.read_text(encoding="utf-8") if rules.exists() else ""
    if "com.google.mlkit.genai" not in old:
        rules.write_text(old + "\n" + keep, encoding="utf-8")
        print("proguard-rules.pro: keep ML Kit GenAI / AICore")


WIDGET_RECEIVER = """        <receiver android:name=".{cls}" android:exported="false" android:label="@string/{label}">
            <intent-filter>
                <action android:name="android.appwidget.action.APPWIDGET_UPDATE" />
            </intent-filter>
            <meta-data android:name="android.appwidget.provider" android:resource="@xml/{info}" />
        </receiver>
"""


def add_widgets(text: str) -> str:
    """Copy native home-screen widget code/resources and register receivers."""
    import shutil
    overlay = ROOT / "tool/android_overlay"
    main = ROOT / "android/app/src/main"
    kotlin_dir = next((p.parent for p in (main / "kotlin").rglob("MainActivity.kt")), None)
    if kotlin_dir is None:
        sys.exit("MainActivity.kt not found")
    for f in (overlay / "kotlin").glob("*.kt"):
        shutil.copy(f, kotlin_dir / f.name)
    for f in (overlay / "res").rglob("*"):
        if f.is_file():
            dest = main / "res" / f.relative_to(overlay / "res")
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(f, dest)
    for cls, label, info in [
        ("BriefingWidgetProvider", "widget_briefing_label", "briefing_widget_info"),
    ]:
        if cls not in text:
            text = text.replace("</application>", WIDGET_RECEIVER.format(cls=cls, label=label, info=info) + "    </application>", 1)
    return text


def patch_root_gradle() -> None:
    """Android Lint crashes analysing a plugin (url_launcher_android) - a lint bug,
    not ours. Dart code is gated by `flutter analyze` + tests instead."""
    kts = ROOT / "android/build.gradle.kts"
    groovy = ROOT / "android/build.gradle"
    gradle = kts if kts.exists() else groovy
    text = gradle.read_text(encoding="utf-8")
    if "lintVital" in text:
        return
    if gradle == kts:
        text += '\nsubprojects {\n    tasks.matching { it.name.startsWith("lintVital") }.configureEach { enabled = false }\n}\n'
    else:
        text += "\nsubprojects {\n    tasks.matching { it.name.startsWith('lintVital') }.configureEach { enabled = false }\n}\n"
    gradle.write_text(text, encoding="utf-8")
    print(f"root {gradle.name} patched (lintVital off)")


def patch_gradle() -> None:
    """ota_update needs core library desugaring."""
    patch_root_gradle()
    kts = ROOT / "android/app/build.gradle.kts"
    groovy = ROOT / "android/app/build.gradle"
    gradle = kts if kts.exists() else groovy
    text = gradle.read_text(encoding="utf-8")
    if "CoreLibraryDesugaring" in text or "coreLibraryDesugaring" in text:
        return
    if gradle == kts:
        text = text.replace("compileOptions {", "compileOptions {\n        isCoreLibraryDesugaringEnabled = true", 1)
        text += '\ndependencies {\n    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")\n}\n'
    else:
        text = text.replace("compileOptions {", "compileOptions {\n        coreLibraryDesugaringEnabled true", 1)
        text += "\ndependencies {\n    coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:2.1.4'\n}\n"
    if "esugaringEnabled" not in text:
        sys.exit("could not find compileOptions block in " + str(gradle))
    gradle.write_text(text, encoding="utf-8")
    print(f"{gradle.name} patched (desugaring)")


if __name__ == "__main__":
    main()
