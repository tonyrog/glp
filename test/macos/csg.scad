// glp macOS check: CSG (difference, intersection) and hull
$fn = 32;
translate([-30, 0, 0]) difference() {
    cube(20, center = true);
    sphere(13);
}
intersection() {
    cube(20, center = true);
    sphere(13);
}
translate([30, 0, 0]) color("red") hull() {
    sphere(5);
    translate([10, 10, 0]) sphere(3);
}
