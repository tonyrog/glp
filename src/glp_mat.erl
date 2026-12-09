%%% 4x4 matrices as 16-tuples in OpenGL (column major) order,
%%% directly usable with glp:multMatrixf/1 and glp:loadMatrixf/1.
-module(glp_mat).
-export([identity/0, translate/3, scale/3, rotate/4, mul/1, mul/2,
         transform/2, inverse_affine/1]).

identity() ->
    {1.0,0.0,0.0,0.0, 0.0,1.0,0.0,0.0, 0.0,0.0,1.0,0.0, 0.0,0.0,0.0,1.0}.

translate(X, Y, Z) ->
    {1.0,0.0,0.0,0.0, 0.0,1.0,0.0,0.0, 0.0,0.0,1.0,0.0,
     float(X),float(Y),float(Z),1.0}.

scale(X, Y, Z) ->
    {float(X),0.0,0.0,0.0, 0.0,float(Y),0.0,0.0, 0.0,0.0,float(Z),0.0,
     0.0,0.0,0.0,1.0}.

%% rotate Deg degrees around axis (X,Y,Z)
rotate(Deg, X0, Y0, Z0) ->
    L = math:sqrt(X0*X0 + Y0*Y0 + Z0*Z0),
    {X, Y, Z} = {X0/L, Y0/L, Z0/L},
    A = Deg * math:pi() / 180,
    C = math:cos(A), S = math:sin(A), T = 1 - C,
    {T*X*X + C,   T*X*Y + S*Z, T*X*Z - S*Y, 0.0,
     T*X*Y - S*Z, T*Y*Y + C,   T*Y*Z + S*X, 0.0,
     T*X*Z + S*Y, T*Y*Z - S*X, T*Z*Z + C,   0.0,
     0.0, 0.0, 0.0, 1.0}.

%% mul([M1, M2, ..., Mn]) = M1 * M2 * ... * Mn (Mn applied first)
mul([M]) -> M;
mul([M | Ms]) -> mul(M, mul(Ms)).

mul({A11,A21,A31,A41, A12,A22,A32,A42, A13,A23,A33,A43, A14,A24,A34,A44},
    {B11,B21,B31,B41, B12,B22,B32,B42, B13,B23,B33,B43, B14,B24,B34,B44}) ->
    {A11*B11+A12*B21+A13*B31+A14*B41,
     A21*B11+A22*B21+A23*B31+A24*B41,
     A31*B11+A32*B21+A33*B31+A34*B41,
     A41*B11+A42*B21+A43*B31+A44*B41,
     A11*B12+A12*B22+A13*B32+A14*B42,
     A21*B12+A22*B22+A23*B32+A24*B42,
     A31*B12+A32*B22+A33*B32+A34*B42,
     A41*B12+A42*B22+A43*B32+A44*B42,
     A11*B13+A12*B23+A13*B33+A14*B43,
     A21*B13+A22*B23+A23*B33+A24*B43,
     A31*B13+A32*B23+A33*B33+A34*B43,
     A41*B13+A42*B23+A43*B33+A44*B43,
     A11*B14+A12*B24+A13*B34+A14*B44,
     A21*B14+A22*B24+A23*B34+A24*B44,
     A31*B14+A32*B24+A33*B34+A34*B44,
     A41*B14+A42*B24+A43*B34+A44*B44}.

%% transform point
transform({M11,M21,M31,_, M12,M22,M32,_, M13,M23,M33,_, M14,M24,M34,_},
          {X, Y, Z}) ->
    {M11*X + M12*Y + M13*Z + M14,
     M21*X + M22*Y + M23*Z + M24,
     M31*X + M32*Y + M33*Z + M34}.

%% inverse of an affine matrix (3x3 + translation), column major
inverse_affine(M) -> glp_3ds:inverse_affine(M).
