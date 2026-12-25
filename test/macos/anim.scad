// glp macOS check: $t animation
$fn = 32;
color("SteelBlue") difference() {
    rotate([0, 0, 360 * $t]) cube([40, 40, 20], center = true);
    translate([60 * $t - 30, 0, 0]) cylinder(r = 8, h = 30, center = true);
}
