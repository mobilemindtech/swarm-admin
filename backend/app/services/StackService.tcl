namespace import ::trails::services::Service

namespace eval ::services {

  oo::class create StackService {
    Service {}

    method all {} {
      my list {} {} -orderby {name}
    }

    method by_name {name} {
      my find {lower(name) = lower(:n)} [dict create n $name]
    }

    # values: fields of Stack (the key and the dates are the service's)
    method add {values} {
      set now [::swarm::now]
      set values [dict remove $values id created_at updated_at]
      my create [dict merge $values [dict create created_at $now updated_at $now]]
    }

    # "" when there is no such stack
    method change {id values} {
      set values [dict remove $values id created_at updated_at]
      my update $id [dict merge $values [dict create updated_at [::swarm::now]]]
    }

    # 1, 0 when there is none; a stack with apps cannot be removed
    method remove {id} {
      if {[::domain::App exists {stack_id = :id} [dict create id $id]]} {
        ::trails::services::invalid {stack "the stack has apps: move or remove them first"}
      }
      my delete $id
    }
  }
}
