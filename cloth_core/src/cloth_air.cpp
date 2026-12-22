// Air resistance (SolverParams::airDrag): the pressure 1/2 rho Cd vn^2 on a triangle moving at vn along its normal through
// the air. Moving edge-on costs nothing, moving flat costs a lot: a falling sheet slips sideways and billows, a hem trails
// behind the leg that swings it.
//
// As a potential in the implicit step, with the normal n and the speed |vn| of the start of the substep (lagged, like the
// friction): force on the triangle = -c |vn| vn' n with c = 1/2 rho Cd A and vn' = (n . (xm - xm_prev) / h - n . wind),
// xm its centroid, so
//     E = 1/2 k (n . xm - d0)^2,   k = c |vn| / h,   d0 = n . xm_prev + h n . wind.
// Quadratic with a positive stiffness: it can only take energy out (relative to the wind) and is stable at any speed.
#include <cmath>

#include "failoring/cloth.hpp"

namespace fl {

void ClothSolver::airLag(Real h) {
    if (!(p_.airDrag > 0) || !(p_.airDensity > 0)) { air_.clear(); return; }
    air_.resize(triC_.size());
    for (size_t t = 0; t < triC_.size(); ++t) {
        const TriC& c = triC_[t];
        const Vec3 &a = xPrev_[c.i0], &b = xPrev_[c.i1], &d = xPrev_[c.i2];
        const Vec3 cr = cross(b - a, d - a);
        const Real l = length(cr);
        AirC& w = air_[t];
        w.k = 0;
        if (l < 1e-14) continue;
        w.n = cr / l;
        const Real vn = dot((v_[c.i0] + v_[c.i1] + v_[c.i2]) * (1.0 / 3.0) - p_.wind, w.n);
        w.k = 0.5 * p_.airDensity * p_.airDrag * (0.5 * l) * std::fabs(vn) / h;
        w.d0 = dot((a + b + d) * (1.0 / 3.0), w.n) + h * dot(p_.wind, w.n);
    }
}

Real ClothSolver::airEnergy(size_t t) const {
    const AirC& w = air_[t];
    const TriC& c = triC_[t];
    const Real s = dot((x_[c.i0] + x_[c.i1] + x_[c.i2]) * (1.0 / 3.0), w.n) - w.d0;
    return 0.5 * w.k * s * s;
}

}  // namespace fl
