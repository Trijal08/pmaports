// SPDX-License-Identifier: Apache-2.0
/*
 * pcsc-lite reader driver (IFD handler) for an embedded Secure Element that
 * speaks Gemalto/Thales' SPI T=1 protocol, through libse-gto -- the transport
 * of Android's android.hardware.secure_element-service.thales HAL.
 *
 * One reader, one slot, a card that is always present.  The device node comes
 * from reader.conf (DEVICENAME), so the same driver serves any such SE;
 * the udev rule shipped alongside names the ST54 eSE /dev/st54spi.
 */

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <syslog.h>

#include <PCSC/ifdhandler.h>

#include "se-gto/libse-gto.h"

#define MAX_ATR		33

struct se_reader {
	struct se_gto_ctx *ctx;
	unsigned char atr[MAX_ATR];
	DWORD atr_len;
	int powered;
};

/* pcscd may call in from several threads; the T=1 link is one exchange at a time. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct se_reader reader;

/* libse-gto filters by its own level (SE_GTO_LOG=0..4 in pcscd's environment). */
static void log_fn(struct se_gto_ctx *ctx, const char *s)
{
	(void)ctx;
	syslog(LOG_DEBUG, "se-gto: %s", s);
}

/*
 * The eSE's own answer to reset is not an ISO 7816-3 ATR (it starts C8 00, not
 * TS = 3B/3F), and pcscd would refuse it or fall back to T=0.  Present a
 * well-formed one instead: direct convention, TD1 announcing T=1, the chip's
 * raw ATR as the historical bytes (so applications and pcsc_scan still see
 * which chip this is), and the TCK that T=1 requires.
 */
static DWORD wrap_atr(const unsigned char *raw, int raw_len, unsigned char *out)
{
	int k = raw_len > 15 ? 15 : raw_len;
	unsigned char tck = 0;
	DWORD n = 0;
	int i;

	out[n++] = 0x3b;		/* TS: direct convention */
	out[n++] = 0x80 | k;		/* T0: TD1 present, K historical bytes */
	out[n++] = 0x01;		/* TD1: T=1, nothing follows */
	memcpy(out + n, raw, k);
	n += k;
	for (i = 1; i < (int)n; i++)
		tck ^= out[i];
	out[n++] = tck;
	return n;
}

static RESPONSECODE power_up(void)
{
	unsigned char raw[MAX_ATR];
	int n;

	n = se_gto_reset(reader.ctx, raw, sizeof(raw));
	if (n < 0) {
		syslog(LOG_ERR, "se-gto: reset failed (%d)", n);
		reader.powered = 0;
		return IFD_COMMUNICATION_ERROR;
	}
	reader.atr_len = wrap_atr(raw, n, reader.atr);
	reader.powered = 1;
	return IFD_SUCCESS;
}

RESPONSECODE IFDHCreateChannelByName(DWORD Lun, LPSTR DeviceName)
{
	RESPONSECODE rc = IFD_SUCCESS;

	(void)Lun;
	pthread_mutex_lock(&lock);
	if (reader.ctx)
		goto out;
	if (se_gto_new(&reader.ctx) < 0) {
		rc = IFD_COMMUNICATION_ERROR;
		goto out;
	}
	se_gto_set_log_fn(reader.ctx, log_fn);
	se_gto_set_gtodev(reader.ctx, DeviceName);
	if (se_gto_open(reader.ctx) < 0) {
		syslog(LOG_ERR, "se-gto: cannot open %s: %s", DeviceName,
		       strerror(errno));
		se_gto_close(reader.ctx);
		reader.ctx = NULL;
		rc = IFD_NO_SUCH_DEVICE;
	}
out:
	pthread_mutex_unlock(&lock);
	return rc;
}

RESPONSECODE IFDHCreateChannel(DWORD Lun, DWORD Channel)
{
	char dev[] = "/dev/st54spi";

	(void)Channel;
	return IFDHCreateChannelByName(Lun, dev);
}

RESPONSECODE IFDHCloseChannel(DWORD Lun)
{
	(void)Lun;
	pthread_mutex_lock(&lock);
	if (reader.ctx)
		se_gto_close(reader.ctx);
	memset(&reader, 0, sizeof(reader));
	pthread_mutex_unlock(&lock);
	return IFD_SUCCESS;
}

RESPONSECODE IFDHGetCapabilities(DWORD Lun, DWORD Tag, PDWORD Length,
				 PUCHAR Value)
{
	RESPONSECODE rc = IFD_SUCCESS;

	(void)Lun;
	pthread_mutex_lock(&lock);
	switch (Tag) {
	case TAG_IFD_ATR:
		if (*Length < reader.atr_len) {
			rc = IFD_ERROR_INSUFFICIENT_BUFFER;
			break;
		}
		memcpy(Value, reader.atr, reader.atr_len);
		*Length = reader.atr_len;
		break;
	case TAG_IFD_SIMULTANEOUS_ACCESS:
	case TAG_IFD_SLOTS_NUMBER:
		if (*Length < 1) {
			rc = IFD_ERROR_INSUFFICIENT_BUFFER;
			break;
		}
		Value[0] = 1;
		*Length = 1;
		break;
	case TAG_IFD_THREAD_SAFE:
	case TAG_IFD_SLOT_THREAD_SAFE:
		if (*Length < 1) {
			rc = IFD_ERROR_INSUFFICIENT_BUFFER;
			break;
		}
		Value[0] = 0;
		*Length = 1;
		break;
	default:
		rc = IFD_ERROR_TAG;
	}
	pthread_mutex_unlock(&lock);
	return rc;
}

RESPONSECODE IFDHSetCapabilities(DWORD Lun, DWORD Tag, DWORD Length,
				 PUCHAR Value)
{
	(void)Lun; (void)Tag; (void)Length; (void)Value;
	return IFD_NOT_SUPPORTED;
}

RESPONSECODE IFDHSetProtocolParameters(DWORD Lun, DWORD Protocol, UCHAR Flags,
				       UCHAR PTS1, UCHAR PTS2, UCHAR PTS3)
{
	(void)Lun; (void)Flags; (void)PTS1; (void)PTS2; (void)PTS3;
	/* The link is T=1 and nothing else; libse-gto negotiates IFSC itself. */
	return Protocol == SCARD_PROTOCOL_T1 ? IFD_SUCCESS :
					       IFD_PROTOCOL_NOT_SUPPORTED;
}

RESPONSECODE IFDHPowerICC(DWORD Lun, DWORD Action, PUCHAR Atr,
			  PDWORD AtrLength)
{
	RESPONSECODE rc = IFD_SUCCESS;

	(void)Lun;
	pthread_mutex_lock(&lock);
	if (!reader.ctx) {
		rc = IFD_COMMUNICATION_ERROR;
		goto out;
	}
	switch (Action) {
	case IFD_POWER_UP:
	case IFD_RESET:
		rc = power_up();
		break;
	case IFD_POWER_DOWN:
		/*
		 * The SE stays powered: its supply and reset lines belong to the
		 * board, not to this link.  Forget the session so the next
		 * power-up resynchronises T=1 with a fresh reset.
		 */
		reader.powered = 0;
		break;
	default:
		rc = IFD_NOT_SUPPORTED;
	}
	if (rc == IFD_SUCCESS && Action != IFD_POWER_DOWN) {
		memcpy(Atr, reader.atr, reader.atr_len);
		*AtrLength = reader.atr_len;
	} else if (AtrLength) {
		*AtrLength = 0;
	}
out:
	pthread_mutex_unlock(&lock);
	return rc;
}

RESPONSECODE IFDHTransmitToICC(DWORD Lun, SCARD_IO_HEADER SendPci,
			       PUCHAR TxBuffer, DWORD TxLength,
			       PUCHAR RxBuffer, PDWORD RxLength,
			       PSCARD_IO_HEADER RecvPci)
{
	RESPONSECODE rc = IFD_SUCCESS;
	int n;

	(void)Lun; (void)SendPci;
	pthread_mutex_lock(&lock);
	if (!reader.ctx || !reader.powered) {
		*RxLength = 0;
		rc = IFD_COMMUNICATION_ERROR;
		goto out;
	}
	n = se_gto_apdu_transmit(reader.ctx, TxBuffer, TxLength, RxBuffer,
				 *RxLength);
	if (n < 0) {
		syslog(LOG_ERR, "se-gto: APDU exchange failed (%d)", n);
		*RxLength = 0;
		rc = IFD_COMMUNICATION_ERROR;
		goto out;
	}
	*RxLength = n;
	if (RecvPci) {
		RecvPci->Protocol = SCARD_PROTOCOL_T1;
		RecvPci->Length = sizeof(*RecvPci);
	}
out:
	pthread_mutex_unlock(&lock);
	return rc;
}

RESPONSECODE IFDHControl(DWORD Lun, DWORD dwControlCode, PUCHAR TxBuffer,
			 DWORD TxLength, PUCHAR RxBuffer, DWORD RxLength,
			 LPDWORD pdwBytesReturned)
{
	(void)Lun; (void)dwControlCode; (void)TxBuffer; (void)TxLength;
	(void)RxBuffer; (void)RxLength;
	if (pdwBytesReturned)
		*pdwBytesReturned = 0;
	return IFD_ERROR_NOT_SUPPORTED;
}

RESPONSECODE IFDHICCPresence(DWORD Lun)
{
	(void)Lun;
	/* An embedded SE cannot be removed. */
	return IFD_ICC_PRESENT;
}
