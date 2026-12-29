package com.swarm.models

import moment.Moment
import org.getshaka.nativeconverter.{Json, NativeConverter}

import scala.scalajs.js
import scala.scalajs.js.Date

case class Service(
  id: String,
  name: String,
  replicas: Option[String] = None,
  ports: Option[String] = None,
  image: Option[String] = None,
  node: Option[String] = None,
  err: Option[String] = None,
  desiredState: Option[String] = None,
  currentState: Option[String] = None
) derives NativeConverter:
  def serviceName = if name.contains(".") then name.split("\\.")(0) else name

  // image is name:tag, without registry and digest; no tag is latest
  def imageName: Option[String] = image.map(_.takeWhile(_ != ':'))
  def imageVersion: Option[String] =
    image.filter(_.nonEmpty).map(_.dropWhile(_ != ':').drop(1)).map(t => if t.isEmpty then "latest" else t)

  // the desired state x the current one: "Running" x "Running 7 hours ago"
  def status: ServiceStatus =
    val desired = desiredState.getOrElse("")
    val current = currentState.getOrElse("").takeWhile(_ != ' ')
    val running = replicas.flatMap(_.takeWhile(_.isDigit).toIntOption).getOrElse(0)
    if replicas.exists(_.startsWith("0/0")) then ServiceStatus.Off
    else if desired == "Running" && current == "Running" then ServiceStatus.Up
    else if running > 0 then ServiceStatus.Partial
    else ServiceStatus.Down

enum ServiceStatus(val label: String, val css: String):
  case Up extends ServiceStatus("UP", "up")
  // some replicas are running, others are not
  case Partial extends ServiceStatus("PARTIAL", "partial")
  case Down extends ServiceStatus("DOWN", "down")
  // no replicas are wanted (scale 0)
  case Off extends ServiceStatus("OFF", "off")

case class CmdResult(error: Option[Boolean] = None, messages: Option[List[String]] = None)
  derives NativeConverter

case class Stack(
  @Json id: Int,
  @Json name: String,
  @Json content: String,
  @Json enabled: Boolean,
  @Json(name = "updated_at") updatedAt: String
) derives NativeConverter

case class AwsCodeBuildApp(
  id: Int,
  alias: String,
  stackVarName: String,
  versionTag: String,
  awsEcrRepositoryName: String,
  awsAccountId: String,
  awsRegion: String,
  awsUrl: String,
  awsProjectName: String,
  codeBase: String,
  buildVars: String,
  lastBuildAt: String,
  stackId: Int,
  updatedAt: String,
  building: Boolean
) derives NativeConverter

case class AwsBuild(
  id: Int,
  buildId: String,
  awsCodebuildAppId: Int,
  logsGroupName: String,
  logsStreamName: String,
  logsDeepLink: String,
  startTime: String,
  endTime: String,
  currentPhase: String,
  buildStatus: String,
  appVersionTag: String,
  createdAt: String,
  updatedAt: String
) derives NativeConverter:

  def completed: Boolean = currentPhase == "COMPLETED"

  def building: Boolean = !completed

case class Stats(
  id: Int,
  description: String,
  @Json(name = "aws_s3_uri") awsS3Uri: String,
  @Json(name = "type") typ: String,
  updatedAt: String
) derives NativeConverter

case class StatsItem(
  time: Double,
  text: String,
  more: String,
  @Json(ignore = true) count: Int,
  @Json(ignore = true) min: Double,
  @Json(ignore = true) max: Double,
  @Json(ignore = true) avg: Double,
  @Json(ignore = true) total: Double,
  @Json(ignore = true) items: List[StatsItem] = Nil,
  @Json(ignore = true) showMore: Boolean
) derives NativeConverter

case class LineChartData(timestamp: String, label: String, value: Double, total: Double)
  derives NativeConverter:

  def date: js.Date = Moment(timestamp.replace("_", ""), "YYMMDDHHmmSS").toDate()

case class PieChartData(label: String, value: Double, total: Double) derives NativeConverter:

  def id: String = label.replaceAll("_", "")
