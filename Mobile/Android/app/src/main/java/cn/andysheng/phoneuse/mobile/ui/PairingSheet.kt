package cn.andysheng.phoneuse.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Cancel
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.data.HostStore
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteAddress
import cn.andysheng.phoneuse.remote.RemoteError
import cn.andysheng.phoneuse.remote.RemoteHost
import cn.andysheng.phoneuse.remote.RemotePairing
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Pairs with a nearby Mac, or one at a typed address, by the code the Mac shows. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PairingSheet(target: PairingTarget, store: HostStore, dismiss: () -> Unit, paired: (RemoteHost) -> Unit) {
    var working by remember { mutableStateOf(false) }
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { !working })
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current

    val initialAddress = remember(target) {
        when (target) {
            is PairingTarget.Address -> target.host?.let { host ->
                (host.enteredAddress ?: host.addresses.firstOrNull()?.let { RemoteAddress(it, null) })?.formatted(host.port)
            } ?: store.lastEnteredAddress
            is PairingTarget.Nearby -> ""
        }
    }
    var address by remember { mutableStateOf(initialAddress) }
    var code by remember { mutableStateOf("") }
    var addressError by remember { mutableStateOf<String?>(null) }
    var pairingError by remember { mutableStateOf<String?>(null) }
    val addressFocus = remember { FocusRequester() }
    val codeFocus = remember { FocusRequester() }
    var codeFocused by remember { mutableStateOf(false) }

    // The nearby entry updates as the Mac opens or closes pairing.
    val mac = (target as? PairingTarget.Nearby)?.mac?.let { initial -> store.nearby.firstOrNull { it.id == initial.id } ?: initial }
    val entered = RemoteAddress.parse(address)

    fun validateAddress(): Boolean {
        if (entered?.port != null) return true
        addressError = if (entered != null) string(R.string.address_add_port, RemoteAddress.format(entered.host, 52345))
                       else string(R.string.address_invalid)
        addressFocus.requestFocus()
        return false
    }

    fun submit() {
        if (working || !RemotePairing.isValidCode(code) || (mac == null && !validateAddress())) return
        working = true
        pairingError = null
        keyboard?.hide()
        scope.launch {
            try {
                val host = if (mac != null) {
                    store.pair(mac, code)
                } else {
                    val typed = entered ?: return@launch
                    store.lastEnteredAddress = typed.formatted()
                    store.pair(typed, code)
                }
                paired(host)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                pairingError = RemoteError.from(e).message ?: e.toString()
                code = ""
            } finally {
                working = false
            }
        }
    }

    LaunchedEffect(Unit) {
        delay(300)
        if (mac == null && entered?.port == null) addressFocus.requestFocus() else codeFocus.requestFocus()
    }
    LaunchedEffect(pairingError) {
        // Back to the code, to type it again.
        if (pairingError != null) {
            delay(300)
            codeFocus.requestFocus()
            keyboard?.show()
        }
    }

    ModalBottomSheet(onDismissRequest = { if (!working) dismiss() }, sheetState = sheet) {
        Column(
            Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).imePadding().navigationBarsPadding()
                .padding(horizontal = 22.dp).padding(bottom = 22.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Column(Modifier.widthIn(max = 500.dp).fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(22.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(stringResource(R.string.pair_mac), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold,
                         modifier = Modifier.weight(1f))
                    TextButton(onClick = dismiss, enabled = !working) { Text(stringResource(R.string.cancel)) }
                }
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        MacIcon(mac?.kind, size = 52.dp)
                        Text(mac?.name ?: stringResource(R.string.pair_by_address), style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                    }
                    Text(
                        if (mac?.pairingOpen == true) stringResource(R.string.pairing_code_hint)
                        else stringResource(R.string.pair_by_address_hint),
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }

                if (mac == null) {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(stringResource(R.string.address), style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                        OutlinedTextField(
                            value = address,
                            onValueChange = {
                                address = it.trim()
                                addressError = null
                                pairingError = null
                            },
                            modifier = Modifier.fillMaxWidth().focusRequester(addressFocus).semantics { contentDescription = string(R.string.mac_address) },
                            enabled = !working,
                            placeholder = { Text("192.168.1.5:52345", fontFamily = FontFamily.Monospace) },
                            textStyle = TextStyle(fontFamily = FontFamily.Monospace),
                            singleLine = true,
                            isError = addressError != null,
                            shape = RoundedCornerShape(14.dp),
                            trailingIcon = if (address.isEmpty()) null else {
                                {
                                    IconButton(onClick = { address = ""; addressFocus.requestFocus() }) {
                                        Icon(Icons.Outlined.Cancel, contentDescription = stringResource(R.string.clear_address))
                                    }
                                }
                            },
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next, autoCorrectEnabled = false),
                            keyboardActions = KeyboardActions(onNext = {
                                if (validateAddress()) {
                                    if (code.length == RemotePairing.CODE_LENGTH) submit() else codeFocus.requestFocus()
                                }
                            }),
                        )
                        addressError?.let { ErrorLabel(it) } ?: Text(
                            stringResource(R.string.address_hint),
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }

                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text(stringResource(R.string.pairing_code), style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    CodeField(
                        code = code,
                        enabled = !working,
                        focused = codeFocused,
                        modifier = Modifier.focusRequester(codeFocus).onFocusChanged { codeFocused = it.isFocused },
                        onChange = { value ->
                            val normalized = value.filter { it in '0'..'9' }.take(RemotePairing.CODE_LENGTH)
                            code = normalized
                            if (normalized.isNotEmpty()) pairingError = null
                            if (normalized.length == RemotePairing.CODE_LENGTH) submit()
                        },
                        focus = { codeFocus.requestFocus(); keyboard?.show() },
                    )
                    when {
                        pairingError != null -> ErrorLabel(pairingError!!)
                        working -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            Text(stringResource(R.string.pairing), style = MaterialTheme.typography.bodyMedium)
                        }
                        else -> Text(stringResource(R.string.pairing_code_footer), style = MaterialTheme.typography.bodySmall,
                                     color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }

                if (!working && code.length == RemotePairing.CODE_LENGTH) {
                    Button(onClick = ::submit, modifier = Modifier.fillMaxWidth().height(50.dp)) { Text(stringResource(R.string.pair)) }
                }
            }
        }
    }
}

@Composable
private fun ErrorLabel(message: String) {
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Icon(Icons.Outlined.ErrorOutline, contentDescription = null, tint = MaterialTheme.colorScheme.error, modifier = Modifier.size(16.dp))
        Text(message, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
    }
}

/** One numeric field drawn as four boxes, so typing, pasting and accessibility stay native. */
@Composable
private fun CodeField(
    code: String,
    enabled: Boolean,
    focused: Boolean,
    modifier: Modifier,
    onChange: (String) -> Unit,
    focus: () -> Unit,
) {
    val accent = MaterialTheme.colorScheme.primary
    Box(
        Modifier.fillMaxWidth().heightIn(min = 56.dp)
            .clickable(interactionSource = remember { MutableInteractionSource() }, indication = null, onClick = focus),
    ) {
        BasicTextField(
            value = code,
            onValueChange = onChange,
            enabled = enabled,
            singleLine = true,
            textStyle = TextStyle(color = Color.Transparent),
            cursorBrush = androidx.compose.ui.graphics.SolidColor(Color.Transparent),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword, imeAction = ImeAction.Done),
            modifier = modifier.matchParentSize().semantics { contentDescription = string(R.string.pairing_code) },
        )
        Row(Modifier.matchParentSize(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            repeat(RemotePairing.CODE_LENGTH) { index ->
                val selected = focused && index == code.length
                Box(
                    Modifier.weight(1f).heightIn(min = 56.dp)
                        .background(MaterialTheme.colorScheme.surfaceContainerHigh, RoundedCornerShape(12.dp))
                        .border(if (selected) 2.dp else 0.5.dp, if (selected) accent else MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(12.dp)),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        if (index < code.length) code[index].toString() else "–",
                        style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold,
                        color = if (index < code.length) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.outline,
                    )
                }
            }
        }
    }
}
