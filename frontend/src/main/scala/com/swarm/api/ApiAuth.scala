package com.swarm.api

import com.swarm.configs.AppConfigs
import org.getshaka.nativeconverter.NativeConverter

import scala.concurrent.Future
import scala.scalajs.js
import com.swarm.api.ApiServer._
import scala.concurrent.ExecutionContext.Implicits.global

object ApiAuth:
  // POST /login of Trails (JSON): {token, user, roles} or {error, otp}
  // (otp: the user has an authenticator and the code is missing or wrong)
  case class ApiAuthResult(
    token: Option[String] = None,
    user: Option[String] = None,
    roles: Option[List[String]] = None,
    error: Option[String] = None,
    otp: Option[Boolean] = None
  ) derives NativeConverter:

    def hasError = this.error.nonEmpty

    def otpRequired = this.otp.contains(true)

    // the token of Trails is "<id>.<expires, seconds>.<signature>"; 12 h
    // (auth.max_age) when it is not
    def expiresAt: Option[Long] =
      token.map { t =>
        t.split('.').lift(1).flatMap(_.toLongOption)
          .getOrElse((new js.Date().getTime() / 1000).toLong + 43200)
      }

  // GET /api/authenticator/pair: a new secret, not saved yet
  case class AuthenticatorPair(secret: String, uri: String, enabled: Boolean) derives NativeConverter

  def login(username: String, password: String, code: String): Future[ApiAuthResult] =
    val url = s"${AppConfigs.serverUrl}/login"
    val payload = js.Dynamic.literal(
      username = username,
      password = password,
      otp = code
    )
    fetch(url, "POST", Some(payload), defaultHeaders)
      .map(r => NativeConverter[ApiAuthResult].fromNative(r))

  // ends the sessions of the user in the server (also the cookie of the
  // websocket and of the downloads)
  def logout(): Future[Unit] =
    fetch(s"${AppConfigs.serverUrl}/logout", "POST", None, defaultHeaders).map(_ => ())

  def authenticatorEnabled: Future[ApiResult[Boolean]] =
    val url = s"${AppConfigs.serverUrl}/api/authenticator/enabled"
    fetch(url, "GET", None, defaultHeaders)
      .map(r => NativeConverter[ApiResult[Boolean]].fromNative(r))

  def authenticatorPair: Future[ApiResult[AuthenticatorPair]] =
    val url = s"${AppConfigs.serverUrl}/api/authenticator/pair"
    fetch(url, "GET", None, defaultHeaders)
      .map(r => NativeConverter[ApiResult[AuthenticatorPair]].fromNative(r))

  // POST /api/authenticator/pair: saves the secret when code is of it
  // (current: a code of the authenticator in use, to replace it)
  def authenticatorConfirm(secret: String, code: String, current: String): Future[ApiResult[Boolean]] =
    val url = s"${AppConfigs.serverUrl}/api/authenticator/pair"
    val payload = js.Dynamic.literal(secret = secret, code = code, current = current)
    fetch(url, "POST", Some(payload), defaultHeaders)
      .map(r => NativeConverter[ApiResult[Boolean]].fromNative(r))
