package com.swarm.pages

import com.raquo.laminar.api.L.*
import com.swarm.api.ApiAuth
import com.swarm.api.ApiAuth.AuthenticatorPair
import com.swarm.api.ApiServer.ApiResult
import com.swarm.services.AuthService
import org.scalajs.dom.window

import scala.concurrent.ExecutionContext.Implicits.global
import scala.util.{Failure, Success}

// The authenticator (TOTP) of the user: a new secret, shown as text and as
// an otpauth:// link (no QR made by an outside service: the secret would go
// to it), saved only after a code of it. Turning it on ends the sessions:
// log in again, with the code.
object AuthenticatorPage:

  private val pair = Var[Option[AuthenticatorPair]](None)
  private val message = Var[Option[(String, Boolean)]](None)
  private val code = Var("")
  private val current = Var("")

  def apply() = node()

  private def error(s: String) = message.set(Some((s, true)))

  private def load =
    message.set(None)
    code.set("")
    current.set("")
    ApiAuth.authenticatorPair.onComplete {
      case Success(ApiResult(Some(p), _, _, _)) => pair.set(Some(p))
      case Success(r)                           => error(r.message.getOrElse("could not make a secret"))
      case Failure(err)                         => error(err.getMessage)
    }

  private def confirm(p: AuthenticatorPair) =
    ApiAuth.authenticatorConfirm(p.secret, code.now(), current.now()).onComplete {
      case Success(ApiResult(Some(true), _, _, _)) =>
        window.alert("Authenticator saved. Log in again, with the code.")
        AuthService.logout()
      case Success(r)   => error(r.message.getOrElse("wrong code"))
      case Failure(err) => error(err.getMessage)
    }

  private def field(lbl: String, v: Var[String]) =
    div(
      cls("mb-2"),
      label(cls("form-label"), lbl),
      input(
        cls("form-control text-center"),
        maxLength(6),
        placeholder("000000"),
        controlled(value <-- v.signal, onInput.mapToValue --> v.writer)
      )
    )

  private def pairing(p: AuthenticatorPair) =
    div(
      p.enabled match
        case true  => div(cls("alert alert-warning"), "You already have an authenticator: this replaces it.")
        case false => emptyNode,
      ol(
        cls("text-start"),
        li("In the authenticator app (Google, Microsoft, 1Password...), add an account by key or by the link."),
        li(
          "Key: ",
          code_(p.secret)
        ),
        li("Link (on the phone): ", a(href(p.uri), "otpauth")),
        li("Enter the code the app shows.")
      ),
      form(
        cls("col-md-4 offset-md-4"),
        if p.enabled then field("code of the current authenticator", current) else emptyNode,
        field("code of the new one", code),
        button(typ("submit"), cls("btn btn-primary"), "SAVE"),
        onSubmit.preventDefault --> (_ => confirm(p))
      )
    )

  private def code_(s: String) =
    com.raquo.laminar.api.L.code(s.grouped(4).mkString(" "))

  private def node() =
    div(
      cls("text-center"),
      onMountCallback(_ => load),
      paddingTop("50px"),
      h2("Authenticator"),
      child.maybe <-- message.signal.map(_.map { (s, err) =>
        div(cls(if err then "alert alert-danger" else "alert alert-info"), s)
      }),
      child.maybe <-- pair.signal.map(_.map(pairing))
    )
