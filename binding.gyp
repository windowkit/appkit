{
  "targets": [
    {
      "target_name": "calayers",
      "sources": [
        "src/addon.mm",
        "src/backend.mm",
        "src/permissions.mm",
        "src/notifications.mm",
        "src/calendars.mm",
        "src/screencolor.mm",
        "src/threaded.mm",
        "src/video.mm",
        "src/player.mm",
        "src/capture.mm",
        "src/systemaudio.mm",
        "src/displaystream.mm",
        "src/filtergraph.mm",
        "src/videocodec.mm",
        "src/accessibility.mm"
      ],
      "include_dirs": [
        "<!@(node -p \"require('node-addon-api').include\")"
      ],
      "defines": ["NAPI_DISABLE_CPP_EXCEPTIONS"],
      "xcode_settings": {
        "OTHER_CPLUSPLUSFLAGS": ["-fobjc-arc", "-std=c++17"],
        "MACOSX_DEPLOYMENT_TARGET": "11.0",
        "CLANG_ENABLE_OBJC_ARC": "YES"
      },
      "link_settings": {
        "libraries": [
          "-framework Cocoa",
          "-framework QuartzCore",
          "-framework Metal",
          "-framework Accelerate",
          "-framework CoreText",
          "-framework CoreGraphics",
          "-framework ImageIO",
          "-framework IOSurface",
          "-framework CoreVideo",
          "-framework VideoToolbox",
          "-framework CoreMedia",
          "-framework UniformTypeIdentifiers",
          "-framework AVFoundation",
          "-framework CoreLocation",
          "-framework IOKit",
          "-framework ApplicationServices",
          "-framework UserNotifications",
          "-framework EventKit",
          "-framework CoreAudio",
          "-framework AudioToolbox",
          "-weak_framework ScreenCaptureKit"
        ]
      }
    }
  ]
}
