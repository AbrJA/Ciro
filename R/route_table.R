# Internal Structure-of-Arrays route metadata table.
# Route ids are 1-based integers matching the router ids, so C++ can access
# handler metadata with direct integer indexing instead of environment lookups.
.new_route_table = function() {
  table = new.env(parent = emptyenv())
  table$n = 0L
  table$handlers = list()
  table$async = logical(0)
  table$defer = logical(0)
  table$parse_body = logical(0)
  table$timeout = numeric(0)
  table$batch = list()
  table$guards = list()
  table$schema = list()
  table
}

.route_table_add = function(table, handler, async = FALSE, defer = FALSE,
                             parse_body = TRUE, timeout = NULL, batch = NULL,
                             guards = list(), schema = NULL) {
  id = table$n + 1L
  table$handlers[[id]] = handler
  table$async[id] = isTRUE(async)
  table$defer[id] = isTRUE(defer)
  table$parse_body[id] = isTRUE(parse_body)
  table$timeout[id] = if (is.null(timeout)) NA_real_ else as.numeric(timeout)
  table$batch[id] = list(batch)
  table$guards[id] = list(guards)
  table$schema[id] = list(schema)
  table$n = id
  id
}
