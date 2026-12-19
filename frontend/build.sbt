resolvers += Resolver.mavenLocal
resolvers += "Mobile Mind" at "https://raw.githubusercontent.com/mobilemindtech/m2/master"

ThisBuild / scalaVersion := "3.10.1"

// the SPA's JS goes to the backend (Trails): backend/public/assets/js/main.js
lazy val backendJs = settingKey[File]("folder of the SPA's JS in the backend")

lazy val app = (project in file("."))
  .enablePlugins(ScalaJSPlugin, PageReload4sPlugin, CopyJSPlugin)
  .settings(
    name := "swarm-admin",
    backendJs := baseDirectory.value / ".." / "backend" / "public" / "assets" / "js",
    // fastLinkJS and fullLinkJS copy <moduleName>.js (and .map) there
    // (CopyJSPlugin of pagereload4s, enabled above)
    moduleName := "main",
    copyJSToPath := backendJs.value,
    // pagereloadStart + ~fastLinkJS: reloads the page when main.js changes.
    // The backend serves the page; in dev, LIVERELOAD=http://localhost:3000
    // puts the script of pagereload4s on it
    pagereload := ReloadConfig(
      pathWatchToReload = backendJs.value,
      watchDefaultTargetToCopy = false,
      reloadURL = "http://localhost:5151/",
      serverPort = 3000
    ),
    libraryDependencies ++= Seq(
      // "com.raquo" %% "laminar" % "18.0.0-M3",
      "ru.pavkin" %% "scala-js-momentjs" % "0.11.0",
      "org.querki" %% "jquery-facade" % "2.2",
      "org.getshaka" %% "native-converter" % "0.10.1",
      "dev.frontroute" %% "frontroute" % "0.20.0-M3",
      "io.scalaland" %% "chimney" % "1.8.2",
      ("org.scala-js" %% "scalajs-java-securerandom" % "1.0.0").cross(CrossVersion.for3Use2_13)
    ),
    scalaJSUseMainModuleInitializer := true
  )

Compile / run / fork := true
ThisBuild / usePipelining := true
