# all.tcl -- run every test suite in its own process; exit 1 on any failure
#
#   tclsh9.0 tests/all.tcl ?suite ...?

set here [file dirname [file normalize [info script]]]
set suites $argv
if {![llength $suites]} {
  set suites [lmap f [lsort [glob -directory $here *.test]] {file rootname [file tail $f]}]
}
set bad {}
foreach s $suites {
  puts "==== $s"
  catch {exec [info nameofexecutable] [file join $here $s.test] 2>@1} out
  puts $out
  if {![regexp {Total\s+(\d+)\s+Passed\s+\d+\s+Skipped\s+\d+\s+Failed\s+(\d+)} $out -> total failed]} {
    lappend bad "$s: no summary"
  } elseif {$failed > 0 || $total == 0} {
    lappend bad "$s: $failed of $total failed"
  }
}
if {[llength $bad]} {
  puts "\nFAILED:\n  [join $bad "\n  "]"
  exit 1
}
puts "\nall suites passed: [join $suites {, }]"
