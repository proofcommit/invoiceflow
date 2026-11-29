package com.proofcommit.invoiceflow.invoice;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import jakarta.validation.Valid;
import jakarta.validation.constraints.DecimalMin;
import jakarta.validation.constraints.Email;
import jakarta.validation.constraints.Future;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

public final class InvoiceRequests {
    private InvoiceRequests() {
    }

    public record CreateInvoice(
        @NotNull UUID customerId,
        @NotBlank @Email @Size(max = 320) String customerEmail,
        @NotBlank @Pattern(regexp = "^[A-Za-z]{3}$") String currency,
        @NotNull @Future LocalDate dueDate,
        @NotEmpty List<@Valid InvoiceLineRequest> lines) {
    }

    public record InvoiceLineRequest(
        @NotBlank @Size(max = 200) String description,
        @Min(1) int quantity,
        @NotNull @DecimalMin("0.01") BigDecimal unitPrice) {
    }

    public record RecordPayment(
        @NotBlank @Size(max = 100) String paymentReference,
        @NotNull @DecimalMin("0.01") BigDecimal amount) {
    }
}
