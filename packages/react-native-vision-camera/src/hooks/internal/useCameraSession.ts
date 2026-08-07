import { useEffect, useState } from 'react'
import type { CameraSession } from '../../specs/session/CameraSession.nitro'
import { VisionCamera } from '../../VisionCamera'

interface Props {
  enableMultiCamSupport: boolean
}

export function useCameraSession({
  enableMultiCamSupport,
}: Props): CameraSession | undefined {
  const [session, setSession] = useState<CameraSession>()

  // session creation
  useEffect(() => {
    let isCanceled = false
    const load = async () => {
      const s = await VisionCamera.createCameraSession(enableMultiCamSupport)
      if (isCanceled) {
        s.dispose()
        return
      }
      setSession(s)
    }
    load()
    return () => {
      isCanceled = true
    }
  }, [enableMultiCamSupport])

  // session teardown
  useEffect(() => {
    return () => {
      // PATCH: dispose() eagerly and deterministically tears the native session down while the
      // object graph is still alive — it stops the session, empties its I/O, and unbinds the preview
      // layers — so the session is already empty before its last reference is dropped, and no later
      // release (any owner, any thread) can dealloc a session that still has I/O attached (the
      // FigCaptureSessionSyncQueue SIGABRT). Replaces the prior stop()+configure([]), which left the
      // preview layer bound via setSessionWithNoConnection.
      session?.dispose()
    }
  }, [session])

  return session
}
