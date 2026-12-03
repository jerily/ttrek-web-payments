# Supply the browser test with exactly the module a mounted application serves.
package require ttrek-web-components 0.1.0
set url [dict get [::ttrek::web::components::resolve stripe-js] module]
puts -nonewline [dict get [::ttrek::web::components::asset [file tail $url]] body]
