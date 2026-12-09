/*
 * glp operation table  (single source of truth)
 *
 *   OP(Name, Signature, GLFunction, Code)
 *
 * Name       Erlang function name (glp:Name/N)
 * Signature  one char per argument:
 *    f  float      (float or integer)
 *    d  double     (float or integer)
 *    i  int
 *    u  unsigned / enum / bitfield (also true|false)
 *    M  matrix, 16 floats: tuple | list | <<_:64/binary>> (native float32)
 *    v  float vector, 1..16 floats: tuple | list | binary
 *    L  list of unsigned (GLuint array)
 *    p  transient data: binary | data() | integer offset | null
 *       (consumed when the command executes)
 *    P  persistent data: data() | integer offset | null
 *       (client arrays, kept alive by the context until replaced)
 *    R  reply reference (synchronous call, always last)
 * GLFunction the GL entry point that must be loaded (none = always ok)
 * Code       executed in the GL thread, a = argument slots, c = context,
 *            bt = batch
 *
 * src/glp_api.hrl is generated from this file:
 *    make -C gen_src glp
 */

/* state */
OP(clearColor,   "ffff",   glClearColor,  fp_glClearColor(AF(0),AF(1),AF(2),AF(3)))
OP(clear,        "u",      glClear,       fp_glClear(AU(0)))
OP(clearDepth,   "d",      glClearDepth,  fp_glClearDepth(AD(0)))
OP(viewport,     "iiii",   glViewport,    fp_glViewport(AI(0),AI(1),AI(2),AI(3)))
OP(scissor,      "iiii",   glScissor,     fp_glScissor(AI(0),AI(1),AI(2),AI(3)))
OP(enable,       "u",      glEnable,      fp_glEnable(AU(0)))
OP(disable,      "u",      glDisable,     fp_glDisable(AU(0)))
OP(depthFunc,    "u",      glDepthFunc,   fp_glDepthFunc(AU(0)))
OP(depthMask,    "u",      glDepthMask,   fp_glDepthMask((GLboolean)AU(0)))
OP(cullFace,     "u",      glCullFace,    fp_glCullFace(AU(0)))
OP(frontFace,    "u",      glFrontFace,   fp_glFrontFace(AU(0)))
OP(blendFunc,    "uu",     glBlendFunc,   fp_glBlendFunc(AU(0),AU(1)))
OP(shadeModel,   "u",      glShadeModel,  fp_glShadeModel(AU(0)))
OP(polygonMode,  "uu",     glPolygonMode, fp_glPolygonMode(AU(0),AU(1)))
OP(hint,         "uu",     glHint,        fp_glHint(AU(0),AU(1)))
OP(lineWidth,    "f",      glLineWidth,   fp_glLineWidth(AF(0)))
OP(pointSize,    "f",      glPointSize,   fp_glPointSize(AF(0)))
OP(pixelStorei,  "ui",     glPixelStorei, fp_glPixelStorei(AU(0),AI(1)))
OP(flush,        "",       glFlush,       fp_glFlush())

/* matrix stack */
OP(matrixMode,   "u",      glMatrixMode,  fp_glMatrixMode(AU(0)))
OP(loadIdentity, "",       glLoadIdentity,fp_glLoadIdentity())
OP(pushMatrix,   "",       glPushMatrix,  fp_glPushMatrix())
OP(popMatrix,    "",       glPopMatrix,   fp_glPopMatrix())
OP(loadMatrixf,  "M",      glLoadMatrixf, fp_glLoadMatrixf(AFV(0)))
OP(multMatrixf,  "M",      glMultMatrixf, fp_glMultMatrixf(AFV(0)))
OP(translatef,   "fff",    glTranslatef,  fp_glTranslatef(AF(0),AF(1),AF(2)))
OP(rotatef,      "ffff",   glRotatef,     fp_glRotatef(AF(0),AF(1),AF(2),AF(3)))
OP(scalef,       "fff",    glScalef,      fp_glScalef(AF(0),AF(1),AF(2)))
OP(frustum,      "dddddd", glFrustum,     fp_glFrustum(AD(0),AD(1),AD(2),AD(3),AD(4),AD(5)))
OP(ortho,        "dddddd", glOrtho,       fp_glOrtho(AD(0),AD(1),AD(2),AD(3),AD(4),AD(5)))

/* immediate mode */
OP(begin,        "u",      glBegin,       { c->in_begin = 1; fp_glBegin(AU(0)); })
OP(end,          "",       glEnd,         { fp_glEnd(); c->in_begin = 0; })
OP(vertex2f,     "ff",     glVertex2f,    fp_glVertex2f(AF(0),AF(1)))
OP(vertex3f,     "fff",    glVertex3f,    fp_glVertex3f(AF(0),AF(1),AF(2)))
OP(color3f,      "fff",    glColor3f,     fp_glColor3f(AF(0),AF(1),AF(2)))
OP(color4f,      "ffff",   glColor4f,     fp_glColor4f(AF(0),AF(1),AF(2),AF(3)))
OP(normal3f,     "fff",    glNormal3f,    fp_glNormal3f(AF(0),AF(1),AF(2)))
OP(texCoord2f,   "ff",     glTexCoord2f,  fp_glTexCoord2f(AF(0),AF(1)))

/* lighting */
OP(lightfv,      "uuv",    glLightfv,     fp_glLightfv(AU(0),AU(1),AFV(2)))
OP(lightModelfv, "uv",     glLightModelfv,fp_glLightModelfv(AU(0),AFV(1)))
OP(materialfv,   "uuv",    glMaterialfv,  fp_glMaterialfv(AU(0),AU(1),AFV(2)))
OP(materialf,    "uuf",    glMaterialf,   fp_glMaterialf(AU(0),AU(1),AF(2)))
OP(colorMaterial,"uu",     glColorMaterial, fp_glColorMaterial(AU(0),AU(1)))

/* vertex arrays / buffer objects */
OP(enableClientState,  "u", glEnableClientState,  fp_glEnableClientState(AU(0)))
OP(disableClientState, "u", glDisableClientState, fp_glDisableClientState(AU(0)))
OP(vertexPointer,   "iuiP", glVertexPointer,
   { HOLD(0,3); fp_glVertexPointer(AI(0),AU(1),AI(2),AP(3)); })
OP(normalPointer,   "uiP",  glNormalPointer,
   { HOLD(1,2); fp_glNormalPointer(AU(0),AI(1),AP(2)); })
OP(colorPointer,    "iuiP", glColorPointer,
   { HOLD(2,3); fp_glColorPointer(AI(0),AU(1),AI(2),AP(3)); })
OP(texCoordPointer, "iuiP", glTexCoordPointer,
   { HOLD(3,3); fp_glTexCoordPointer(AI(0),AU(1),AI(2),AP(3)); })
OP(drawArrays,      "uii",  glDrawArrays,  fp_glDrawArrays(AU(0),AI(1),AI(2)))
OP(drawElements,    "uiup", glDrawElements,fp_glDrawElements(AU(0),AI(1),AU(2),AP(3)))
OP(bindBuffer,      "uu",   glBindBuffer,  fp_glBindBuffer(AU(0),AU(1)))
OP(bufferData,      "upu",  glBufferData,
   fp_glBufferData(AU(0),(GLsizeiptr)APSZ(1),AP(1),AU(2)))
OP(bufferSubData,   "uip",  glBufferSubData,
   fp_glBufferSubData(AU(0),(GLintptr)AI(1),(GLsizeiptr)APSZ(2),AP(2)))
OP(deleteBuffers,   "L",    glDeleteBuffers, fp_glDeleteBuffers(ALEN(0),AUV(0)))

/* textures */
OP(bindTexture,     "uu",   glBindTexture,   fp_glBindTexture(AU(0),AU(1)))
OP(texParameteri,   "uui",  glTexParameteri, fp_glTexParameteri(AU(0),AU(1),AI(2)))
OP(texImage2D,      "uiiiiiuup", glTexImage2D,
   fp_glTexImage2D(AU(0),AI(1),AI(2),AI(3),AI(4),AI(5),AU(6),AU(7),AP(8)))
OP(deleteTextures,  "L",    glDeleteTextures, fp_glDeleteTextures(ALEN(0),AUV(0)))

/* framebuffer objects (GL 3.0 / ARB_framebuffer_object), offscreen */
OP(bindFramebuffer,      "uu",   glBindFramebuffer, fp_glBindFramebuffer(AU(0),AU(1)))
OP(deleteFramebuffers,   "L",    glDeleteFramebuffers,
   fp_glDeleteFramebuffers(ALEN(0),AUV(0)))
OP(framebufferRenderbuffer, "uuuu", glFramebufferRenderbuffer,
   fp_glFramebufferRenderbuffer(AU(0),AU(1),AU(2),AU(3)))
OP(framebufferTexture2D, "uuuui", glFramebufferTexture2D,
   fp_glFramebufferTexture2D(AU(0),AU(1),AU(2),AU(3),AI(4)))
OP(bindRenderbuffer,     "uu",   glBindRenderbuffer, fp_glBindRenderbuffer(AU(0),AU(1)))
OP(deleteRenderbuffers,  "L",    glDeleteRenderbuffers,
   fp_glDeleteRenderbuffers(ALEN(0),AUV(0)))
OP(renderbufferStorage,  "uuii", glRenderbufferStorage,
   fp_glRenderbufferStorage(AU(0),AU(1),AI(2),AI(3)))

/* display lists */
OP(newList,         "uu",   glNewList,     fp_glNewList(AU(0),AU(1)))
OP(endList,         "",     glEndList,     fp_glEndList())
OP(callList,        "u",    glCallList,    fp_glCallList(AU(0)))
OP(deleteLists,     "ui",   glDeleteLists, fp_glDeleteLists(AU(0),AI(1)))

/* window system */
OP(swapBuffers,     "",     none,          ctx_swap(c))
/* the window changed size (wayland: resizes the wl_egl_window, X: no-op) */
OP(resizeSurface,   "ii",   none,          ctx_resize(c, (int)a[0].i, (int)a[1].i))
/* the window moved in its toplevel (wayland subsurface: wx, else no-op) */
OP(moveSurface,     "ii",   none,          ctx_move(c, (int)a[0].i, (int)a[1].i))

/* synchronous (reply) */
OP(getError,    "R",       glGetError,  REPLY(0, enif_make_uint(E, fp_glGetError())))
OP(getString,   "uR",      glGetString,
   REPLY(1, make_cstr(E, (const char*) fp_glGetString(AU(0)))))
OP(genBuffers,  "iR",      glGenBuffers, REPLY(1, gen_names(E, fp_glGenBuffers, AI(0))))
OP(genTextures, "iR",      glGenTextures,REPLY(1, gen_names(E, fp_glGenTextures, AI(0))))
OP(genLists,    "iR",      glGenLists,   REPLY(1, enif_make_uint(E, fp_glGenLists(AI(0)))))
OP(readPixels,  "iiiiuuR", glReadPixels,
   REPLY(6, read_pixels(E, AI(0),AI(1),AI(2),AI(3),AU(4),AU(5))))
OP(readImage,   "iiiiuuR", glReadPixels,   /* rows top first */
   REPLY(6, read_image(E, AI(0),AI(1),AI(2),AI(3),AU(4),AU(5))))
OP(genFramebuffers,  "iR", glGenFramebuffers,
   REPLY(1, gen_names(E, fp_glGenFramebuffers, AI(0))))
OP(genRenderbuffers, "iR", glGenRenderbuffers,
   REPLY(1, gen_names(E, fp_glGenRenderbuffers, AI(0))))
OP(checkFramebufferStatus, "uR", glCheckFramebufferStatus,
   REPLY(1, enif_make_uint(E, fp_glCheckFramebufferStatus(AU(0)))))
OP(finish,      "R",       glFinish,     { fp_glFinish(); REPLY(0, ATOM(ok)); })
OP(stats,       "R",       none,         REPLY(0, ctx_stats(E, c)))

/* the rest of the GL API, generated from the GL headers
   (gen_src/glp_gen_gl.erl, make -C gen_src gl), hand written ops above
   take precedence */
#include "glp_ops_gl.h"
