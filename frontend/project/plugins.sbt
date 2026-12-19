// pagereload4s is published in ~/.m2 (publishLocal) and in the Mobile Mind m2
resolvers += Resolver.mavenLocal
resolvers += "Mobile Mind" at "https://raw.githubusercontent.com/mobilemindtech/m2/master"

addSbtPlugin("org.scala-js" % "sbt-scalajs" % "1.23.0")
addSbtPlugin("br.com.mobilemind" % "pagereload4s" % "0.4.1")
