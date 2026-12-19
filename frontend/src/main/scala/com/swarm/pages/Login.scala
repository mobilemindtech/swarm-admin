package com.swarm.pages

import com.raquo.laminar.api.L.*
import com.swarm.api.ApiAuth
import com.swarm.services.AuthService.{OtpRequired, UserLogin}
import com.swarm.services.{AuthService, Router}

import scala.concurrent.ExecutionContext.Implicits.global
import scala.util.{Failure, Success}

object Login:

  private val message = Var[Option[String]](None)
  private val stateVar = Var(UserLogin())
  private val useAuthenticator = Var[Option[Boolean]](None)

  def apply() = node()

  private def loginSubmitter = Observer[UserLogin] { state =>
    if !state.validate then message.update(_ => Some("Enter with username and password"))
    else login(state)
  }

  private def login(u: UserLogin) =
    AuthService.login(u).onComplete {
      case Success(_) => Router.home()
      case Failure(err: OtpRequired) =>
        // the code field, only for the users with an authenticator
        useAuthenticator.update(_ => Some(true))
        message.update(_ => Some(err.getMessage))
      case Failure(err) => message.update(_ => Some(s"${err.getMessage}"))
    }
  private def inputCode =
    div(
      cls("mb-1"),
      label(cls("form-label"), "code"),
      input(
        idAttr("code"),
        cls("form-control"),
        onInput.mapToValue --> stateVar.updater[String]((state, s) => state.copy(code = s))
      )
    )
  def node() =
    div(
      cls("row"),
      div(
        cls("col-xs-12 col-md-4 offset-md-4"),
        form(
          cls("login"),
          h2(cls("title text-center"), "Login"),
          child.maybe <-- message.signal.map(_.map(s => {
            div(
              cls("alert alert-danger"),
              span(s)
            )
          })),
          div(
            cls("mb-1"),
            label(cls("form-label"), "username"),
            input(
              idAttr("username"),
              cls("form-control"),
              onInput.mapToValue --> stateVar.updater[String]((state, s) =>
                state.copy(username = s)
              )
            )
          ),
          div(
            cls("mb-1"),
            label(cls("form-label"), "password"),
            input(
              idAttr("password"),
              typ("password"),
              cls("form-control"),
              onInput.mapToValue --> stateVar.updater[String]((state, s) =>
                state.copy(password = s)
              )
            )
          ),
          child.maybe <-- useAuthenticator.signal.map(_.filter(identity).map(_ => inputCode)),
          div(
            button(
              "ENTER",
              typ("submit")
            )
          ),
          onSubmit.preventDefault.mapTo(stateVar.now()) --> loginSubmitter
        )
      )
    )
