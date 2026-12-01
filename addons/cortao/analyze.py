"""Analyze benchmark.gd quality captures (Python + NumPy), in linear visibility."""
from pathlib import Path
import sys
import numpy as np


def masks():
    # Explicit spherical cap intersections at the LUT's texel centers. Upstream
    # additionally guarantees each ray at least one texel per radius slice.
    i = np.arange(32)
    a = i * np.pi * (3 - np.sqrt(5))
    r = np.sqrt((i + .5) / 32)
    rays = np.array([r * np.cos(a), r * np.sin(a), np.sqrt(1-r*r)])
    y, x = (np.indices((24, 24)) + .5) / 12 - 1
    z = np.maximum(1-x*x-y*y, 0)
    scores = np.stack([2*x*np.sqrt(z), 2*y*np.sqrt(z), 2*z-1], -1) @ rays
    dots = scores.reshape(-1, 32)
    table = np.fromfile(Path(__file__).with_name('24x24x16x32_R32_UINT.bin'), '<u4').reshape(16,-1)
    for layer in range(16):
        hits = dots > 1 - ((layer+.5)/16)**2
        hits[dots.argmax(axis=0), i] = True
        np.testing.assert_array_equal(np.sum(hits.astype('uint32') << i,axis=1), table[layer])


def analyze(folder, subject):
    def load(pose, mode, seed=0):
        path = folder / f'{subject}_{pose}_{mode}_{seed}.rg8'
        return np.fromfile(path, 'uint8').reshape(361, 641, 2)

    ref = np.stack([np.mean([load(p,4,s)[:,:,0] for s in range(8)],axis=0) for p in range(6)]) / 255
    for mode in [0,1,2,3,5,6,7]:
        raw = np.stack([load(p,mode) for p in range(6)])
        a = raw[:,:,:,0] / 255
        error = a-ref
        # Excess screen-space gradient across an 8-pixel boundary and excess
        # frame delta relative to the moving reference, not optical-flow error.
        seam = (abs(np.diff(error,axis=2)[:,:,7::8]).mean()+abs(np.diff(error,axis=1)[:,7::8,:]).mean())/2
        motion = abs(np.diff(error,axis=0)).mean()
        extra = raw[:,:,:,1]/255
        if mode==3:
            assert extra.mean()>0 and np.all(extra <= 1-a+1/255), 'Far-only occlusion must contribute a subset of blocked rays'
        if mode == 7:
            spatial_error = np.stack([load(p,5)[:,:,0] for p in range(6)])/255-ref
            assert motion < abs(np.diff(spatial_error,axis=0)).mean(), 'Reprojection must reduce motion delta error'
        if mode in (5,6):
            original = np.stack([load(p,mode-3) for p in range(6)])
            np.testing.assert_array_equal(raw[:,:,:,1],original[:,:,:,1])
            # Same camera, rays and seed: only the spatial filter changes.
            raw_rmse = np.mean((original[:,:,:,0]/255-ref)**2)**.5
            assert np.mean(error**2)**.5 < .9*raw_rmse, 'Filter must measurably reduce visibility error'
        if subject=='contacts':
            # At the initial known camera, the cube foot must darken the slab;
            # an isolated patch of the same slab outside the AO radius stays lit.
            foot = a[0,245:253,195:271].mean()
            plane = a[0,278:290,200:268].mean()
            assert plane > .95 and plane-foot > .2, (foot,plane)
        print(f'{subject},{mode},{abs(error).mean():.5f},{np.mean(error**2)**.5:.5f},'
              f'{seam:.5f},{motion:.5f},{extra.mean():.5f}')

    def capture(name):
        return np.fromfile(folder/(name+'.rg8'),'uint8').reshape(361,641,2)[:,:,0]/255

    if subject=='contacts':
        after = np.mean([capture(f'uncover_ref_{s}') for s in range(8)],axis=0)
        changed = abs(after-ref[-1]) > .2
        assert changed.sum()>1000 and abs(capture('uncover')-after)[changed].mean()<.05, 'Stale moving-box shadow'
    else:
        np.testing.assert_allclose(capture('cut'),capture('cut_spatial'),atol=1/255)


if __name__=='__main__':
    masks()
    print('subject,mode,MAE,RMSE,seam_gradient_MAE,motion_delta_MAE,far_extra_occlusion')
    for name in ['contacts','sponza']:
        analyze(Path(sys.argv[1]),name)
