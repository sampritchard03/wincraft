Models for the critters (scripts/world/critters.gd MODELS). Put a .glb here
under one of these names and it's used in place of that critter's
placeholder; without it the placeholder made in code is used.

  bird.glb        a bird, wings up (gliding)
  bird_down.glb   wings down (else bird.glb)
  bird_sit.glb    sitting, wings folded (else bird.glb)
  fish.glb        a fish
  night_worm.glb  a night worm: rigged, one mesh for all of it, its bones a
                  chain from the head (the root bone) to the tail tip
                  (scripts/objects/entities/chain_body.gd)

Facing -Z, upright, coloured with vertex colours (as the creatures' models:
shaders/entity.gdshader). Each is fitted to its placeholder's size (its
longest side) and middle, so the size it's made at doesn't matter.

The big worm's whole-body model is its scene's body_model
(scenes/entities/worm.tscn, worm.gd): a rigged .glb the same way as the
night worm's.
