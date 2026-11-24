if {[package vsatisfies [package provide Tcl] 9.1]} {
    package ifneeded web-payments 0.1.1 [list source [file join $dir library payments.tcl]]
}
package ifneeded web-payments::manifest 0.1.0 [list apply {{dir} {
    package require web-core
    ::web::core::register web-payments $dir
    package provide web-payments::manifest 0.1.0
}} $dir]
