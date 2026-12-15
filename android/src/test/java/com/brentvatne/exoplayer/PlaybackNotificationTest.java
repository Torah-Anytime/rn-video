package com.brentvatne.exoplayer;

import android.app.ForegroundServiceStartNotAllowedException;
import android.app.Notification;
import android.app.NotificationManager;
import android.app.Service;
import android.app.UiModeManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.res.Configuration;
import androidx.core.app.NotificationCompat;
import androidx.media3.common.MediaItem;
import androidx.media3.common.Player;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.session.MediaSession;
import androidx.media3.session.MediaStyleNotificationHelper;
import java.lang.reflect.Field;
import org.junit.Test;
import org.mockito.ArgumentCaptor;
import org.mockito.MockedConstruction;

import static org.junit.Assert.*;
import static org.mockito.Mockito.*;

public class PlaybackNotificationTest {
    @Test
    public void loadingAnItemBindsWithoutStartingAndClearingItUnbinds() throws Exception {
        CentralizedPlaybackManager manager = spy(new CentralizedPlaybackManager());
        Context app = mock(Context.class);
        doReturn(app).when(manager).getApplicationContext();
        ExoPlayer player = mock(ExoPlayer.class);
        setField(manager, "player", player);
        manager.onBind(new Intent());
        ArgumentCaptor<Player.Listener> listener = ArgumentCaptor.forClass(Player.Listener.class);
        verify(player).addListener(listener.capture());
        when(app.startForegroundService(any())).thenThrow(ForegroundServiceStartNotAllowedException.class);
        doReturn(true).when(manager).bindService(any(), any(), anyInt());

        listener.getValue().onMediaItemTransition(MediaItem.EMPTY, 0);
        listener.getValue().onMediaItemTransition(MediaItem.EMPTY, 0);
        verify(app, never()).startForegroundService(any());
        verify(manager).bindService(any(), any(), anyInt());
        listener.getValue().onMediaItemTransition(null, 0);
        verify(manager).unbindService(any());
    }

    @Test
    public void serviceRestartCannotPromoteAPlaceholder() {
        CentralizedPlaybackNotificationManager service = service();
        doThrow(ForegroundServiceStartNotAllowedException.class).when(service).startForeground(anyInt(), any());
        try (MockedConstruction<NotificationCompat.Builder> builders = mockConstruction(
                NotificationCompat.Builder.class, withSettings().defaultAnswer(RETURNS_SELF))) {
            assertEquals(Service.START_NOT_STICKY, service.onStartCommand(null, 0, 7));
            verify(service, never()).startForeground(anyInt(), any());
        }
    }

    @Test
    public void unbindingRetiresTheSessionBeforeLateUpdates() throws Exception {
        CentralizedPlaybackNotificationManager service = service();
        MediaSession session = mock(MediaSession.class);
        setField(service, "mediaSession", session);
        doNothing().when(service).removeSession(session);

        service.onUnbind(new Intent());
        verify(session).release();
        service.onUpdateNotification(session, true);
        verify(service, never()).startForegroundService(any());
    }

    @Test
    public void resumeSkipsPausedIdleAndCarPlayback() throws Exception {
        CentralizedPlaybackNotificationManager service = service();
        Player player = mock(Player.class);
        MediaSession session = mock(MediaSession.class);
        setField(service, "player", player);
        setField(service, "mediaSession", session);
        when(player.getPlaybackState()).thenReturn(Player.STATE_READY);
        service.ensurePlaybackNotification();
        when(player.getPlayWhenReady()).thenReturn(true);
        when(player.getPlaybackState()).thenReturn(Player.STATE_IDLE);
        service.ensurePlaybackNotification();
        verify(service, never()).onUpdateNotification(any(), anyBoolean());

        UiModeManager mode = (UiModeManager) service.getSystemService(Context.UI_MODE_SERVICE);
        when(mode.getCurrentModeType()).thenReturn(Configuration.UI_MODE_TYPE_CAR);
        when(player.getPlaybackState()).thenReturn(Player.STATE_BUFFERING);
        service.ensurePlaybackNotification();
        verify(service).onUpdateNotification(session, true);
        verify(service, never()).startForegroundService(any());
    }

    @Test
    public void deniedStartOrPromotionCanRetryWithTheSameSession() throws Exception {
        CentralizedPlaybackNotificationManager service = service();
        MediaSession session = mock(MediaSession.class);
        Player player = mock(Player.class);
        setField(service, "player", player);
        setField(service, "mediaSession", session);
        Notification notification = mock(Notification.class);
        ComponentName component = mock(ComponentName.class);
        doThrow(ForegroundServiceStartNotAllowedException.class).doReturn(component)
                .when(service).startForegroundService(any());
        doThrow(ForegroundServiceStartNotAllowedException.class).doNothing()
                .when(service).startForeground(anyInt(), any());

        try (MockedConstruction<MediaStyleNotificationHelper.MediaStyle> styles =
                     mockConstruction(MediaStyleNotificationHelper.MediaStyle.class);
             MockedConstruction<NotificationCompat.Builder> builders = mockConstruction(
                     NotificationCompat.Builder.class, withSettings().defaultAnswer(RETURNS_SELF),
                     (builder, context) -> when(builder.build()).thenReturn(notification))) {
            service.onUpdateNotification(session, false);
            verify(service, never()).startForegroundService(any());

            // Denial at the initial request must skip promotion.
            service.onUpdateNotification(session, true);
            verify(service).startForegroundService(any());
            verify(service, never()).startForeground(anyInt(), any());
            verify(service).stopSelf();

            // The OS can also deny promotion after accepting the request.
            service.onUpdateNotification(session, true);
            verify(service).startForeground(player.hashCode(), notification);
            verify(service, times(2)).stopSelf();

            when(player.getPlayWhenReady()).thenReturn(true);
            when(player.getPlaybackState()).thenReturn(Player.STATE_READY);
            service.ensurePlaybackNotification();
            verify(service, times(2)).startForeground(player.hashCode(), notification);
            service.onUpdateNotification(session, true);
            verify(service, times(3)).startForegroundService(any());
            verify(service, times(2)).startForeground(player.hashCode(), notification);
            verify(player, never()).stop();
        }
    }

    private static CentralizedPlaybackNotificationManager service() {
        CentralizedPlaybackNotificationManager service = mock(CentralizedPlaybackNotificationManager.class, CALLS_REAL_METHODS);
        doReturn(mock(NotificationManager.class)).when(service).getSystemService(Context.NOTIFICATION_SERVICE);
        doReturn(mock(UiModeManager.class)).when(service).getSystemService(Context.UI_MODE_SERVICE);
        return service;
    }

    private static void setField(Object target, String name, Object value) throws Exception {
        Field field = target.getClass().getDeclaredField(name);
        field.setAccessible(true);
        field.set(target, value);
    }
}
