if {[package vsatisfies [package provide Tcl] 9.1]} {
    package ifneeded ttrek-web-payments 0.2.6 [list source [file join $dir library payments.tcl]]
}
package ifneeded ttrek-web-payments::manifest 0.2.6 [list apply {{dir} {
    package require ttrek-web-core 0.3.3
    ::ttrek::web::core::register ttrek-web-payments $dir
    package provide ttrek-web-payments::manifest 0.2.6
}} $dir]

package ifneeded ttrek-web-payments::handler 1.7 [list source [file join $dir library handler.tcl]]
