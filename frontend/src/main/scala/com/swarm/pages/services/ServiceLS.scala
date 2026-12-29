package com.swarm.pages.services

import com.raquo.laminar.api.L.*
import com.swarm.api.ApiDockerService
import com.swarm.api.ApiServer.ApiResult
import com.swarm.models.Service
import com.swarm.pages.adm.stack.StackForm.message
import com.swarm.pages.comps.Theme.{breadcrumb, breadcrumbItem, terminal}
import com.swarm.pages.stacks.StackManager.message
import com.swarm.util.ApiErrorHandle

import scala.concurrent.ExecutionContext.Implicits.global
import scala.scalajs.js
import scala.util.{Failure, Success}

object ServiceLS:

  enum View:
    case List, Large

  private val servicesVar = Var(List[Service]())
  private val message = Var[Option[String]](None)
  private val view = Var(View.Large)

  def apply() = node()

  private def apiSync() =
    ApiDockerService.ls().onComplete {
      ApiErrorHandle.handle(message) { case Success(ApiResult(Some(service), _, _, _)) =>
        servicesVar.update(_ => service)
      }
    }
  private def mount() = apiSync()

  private def node() =
    div(
      breadcrumb(
        breadcrumbItem(
          a(
            href("#"),
            span(s"docker service ls"),
            onClick --> (_ => apiSync())
          ),
          true
        )
      ),
      child.maybe <-- message.signal
        .map(_.map(s => {
          div(
            cls("alert alert-danger"),
            span(s)
          )
        })),
      viewMode(),
      child <-- view.signal
        .map(v => if v == View.List then terminal(tb()) else terminal(items()))
    )

  private def viewMode() =
    div(
      a(
        cls("pull-right"),
        span(
          cls <-- view.signal
            .map(v => if v == View.List then "fa fa-th-list fa-selected" else "fa fa-th-list")
        ),
        onClick --> (_ => view.update(_ => View.List))
      ),
      a(
        cls("pull-right"),
        styleAttr("margin-right: 15px"),
        span(
          cls <-- view.signal
            .map(v => if v == View.Large then "fa fa-th-large fa-selected" else "fa fa-th-large")
        ),
        onClick --> (_ => view.update(_ => View.Large))
      )
    )

  private def items() =
    div(
      onMountCallback(_ => mount()),
      cls("service-boxes"),
      children <-- servicesVar.signal.map(_.map(box))
    )

  private def box(v: Service) =
    val status = v.status
    div(
      cls(s"service-box ${status.css}"),
      div(
        cls("service-box-head"),
        a(href(s"/docker/service/ps/${v.id}"), title(v.name), v.name),
        span(cls("service-status"), status.label)
      ),
      boxLine("image", v.imageName),
      boxLine("version", v.imageVersion),
      boxLine("node", v.node),
      boxLine("replicas", v.replicas),
      boxLine("ports", v.ports),
      boxLine("desired", v.desiredState),
      boxLine("current", v.currentState),
      v.err.filter(_.nonEmpty).map(e => div(cls("service-box-err"), e))
    )

  private def boxLine(label: String, value: Option[String]) =
    div(
      cls("service-box-line"),
      span(label),
      span(value.filter(_.nonEmpty).getOrElse("-"))
    )

  private def tb() =
    table(
      onMountCallback(_ => mount()),
      styleAttr("width: 100%; min-width: 100%"),
      thead(
        tr(
          List("ID", "NAME", "IMAGE", "REPLICAS", "PORTS").map(c => th(c))
        )
      ),
      tbody(
        children <-- servicesVar.signal.map(_.map(v => {
          tr(
            td(
              dataAttr("title")("ID"),
              a(href(s"/docker/service/ps/${v.id}"), v.id)
            ),
            td(
              dataAttr("title")("NAME"),
              v.name
            ),
            td(
              dataAttr("title")("IMAGE"),
              v.image
            ),
            td(
              dataAttr("title")("REPLICAS"),
              v.replicas.getOrElse("-")
            ),
            td(
              dataAttr("title")("PORTS"),
              v.ports.getOrElse("-")
            )
          )
        }))
      )
    )
