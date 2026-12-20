# Blender with CUDA/OptiX for Cycles on the 2070 Super: photoreal renders of the
# Loyola apartment (the_construct domains/home/plans, Sweet Home 3D model
# exported to Blender). Render headless:
#   blender -b scene.blend -E CYCLES -o //out_ -f 1 -- --cycles-device OPTIX
# pkgsCuda keeps CUDA per package (modules/cuda-cache.nix). Checked 2026-12-20
# against mantle's pin: blender-5.2.3 substitutes from cache.nixos-cuda.org.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.pkgsCuda.blender ];
}
